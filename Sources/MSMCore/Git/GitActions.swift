import Foundation

public struct BackupEntry: Codable, Hashable, Sendable {
    /// 相对工作区根目录的路径；目录以 / 结尾。
    public var path: String
    public var bytes: Int64
    /// untracked：未被 git 跟踪也未被忽略；ignored：被 .gitignore 忽略。
    public var kind: String
    public var included: Bool
    public var reason: String
}

public struct GitActionPreview: Codable, Sendable {
    public var operation: GitOperation
    public var title: String
    public var target: String
    public var blockers: [String]
    public var warnings: [String]
    public var steps: [String]
    public var backup: [BackupEntry]
    public var estimatedBytes: Int64

    public var canExecute: Bool { blockers.isEmpty }
    public var backupBytes: Int64 { backup.filter(\.included).reduce(0) { $0 + $1.bytes } }
}

public struct GitActionOutcome: Sendable {
    public var action: String
    public var bytesBefore: Int64
    public var bytesAfter: Int64
    public var status: ItemStatus
    public var message: String?
    public var detail: String?
}

/// 仓库级清理操作。执行前一律重新读取最新状态再判断，盘点结果只用于展示。
public struct GitActions {
    let engine: Engine

    public init(engine: Engine) { self.engine = engine }

    /// 被忽略但可以重新生成的目录名：不备份。
    static let regenerableNames: Set<String> = [
        "build", ".gradle", ".cxx", ".externalNativeBuild", "node_modules", ".kotlin", "DerivedData", "Pods", ".build",
        "target", "dist", "out", ".next", ".nuxt", ".turbo", ".cache", "__pycache__", ".pytest_cache", ".mypy_cache",
        ".venv", "venv", ".tox", ".hvigor", "oh_modules", ".DS_Store", ".swiftpm", "captures", ".parcel-cache",
        "coverage", ".dart_tool", "intermediates", "generated", ".idea/caches", ".uv-cache"
    ]
    /// 被忽略的条目超过这个大小时不备份（视为可再生成的产物）。
    static let ignoredBackupLimit: Int64 = 100_000_000

    private var inventory: GitInventoryService { GitInventoryService(engine: engine) }

    // MARK: - 预览

    public func preview(_ operation: GitOperation) -> GitActionPreview {
        var preview = GitActionPreview(operation: operation, title: operation.title, target: operation.path, blockers: [], warnings: [], steps: [], backup: [], estimatedBytes: 0)
        switch operation {
        case .pruneWorktrees(let commonDir):
            let clone = freshClone(commonDir)
            let stale = clone?.prunableWorktrees ?? []
            if stale.isEmpty { preview.blockers.append("没有失效的 worktree 登记") }
            preview.estimatedBytes = stale.reduce(0) { $0 + $1.adminBytes }
            preview.steps = stale.map { "逐条检查后移除登记：\(PathUtil.display($0.path))（\($0.adminName ?? "-")，\(Format.bytes($0.adminBytes))）" }

        case .removeWorktree(let commonDir, let path):
            let normalized = PathUtil.normalize(path)
            appendProtectedBlocker(&preview, path: normalized)
            guard let worktree = freshWorktree(commonDir: commonDir, path: path) else {
                preview.blockers.append("在 \(PathUtil.display(commonDir)) 的 worktree 列表里找不到该路径")
                return preview
            }
            preview.blockers += worktree.removalBlockers
            preview.estimatedBytes = worktree.bytes + worktree.adminBytes
            if worktree.exists {
                appendHiddenIndexBlocker(&preview, worktree: normalized)
                appendNestedRepoBlocker(&preview, path: normalized)
                if let entries = backupCandidates(worktree: path) {
                    preview.backup = entries
                } else {
                    preview.blockers.append("无法读取未跟踪文件清单（git ls-files 失败），已拦截")
                }
            }
            if let unpushed = worktree.unpushedOnHead, unpushed > 0, !worktree.detached {
                preview.warnings.append("分支 \(worktree.branch ?? "-") 有 \(unpushed) 个提交还没推送；移除 worktree 不会删除分支，提交仍保留在仓库里")
            }
            preview.steps = stepsForBackup(preview.backup) + [
                engine.config.deletionMode == .trash ? "把 \(PathUtil.display(path)) 移入废纸篓，然后只删除它自己的 worktrees 登记" : "git worktree remove --force \(PathUtil.display(path))",
                worktree.detached
                    ? "detached HEAD 上没有独有提交，移除不会丢提交"
                    : "分支 \(worktree.branch ?? "-") 保留在仓库中，需要时可用 git worktree add 重新检出"
            ]

        case .deleteClone(let commonDir, let path):
            guard let clone = freshClone(commonDir), let main = clone.main else {
                preview.blockers.append("无法读取仓库信息")
                return preview
            }
            let normalized = PathUtil.normalize(path)
            appendProtectedBlocker(&preview, path: normalized)
            if normalized != PathUtil.normalize(clone.mainWorktree ?? "") {
                preview.blockers.append("只能按主工作区删除仓库，当前目标是 \(PathUtil.display(normalized))")
            }
            preview.blockers += clone.deletionBlockers
            preview.estimatedBytes = main.bytes + clone.gitDirBytes
            appendDeleteCloneChecks(&preview, clone: clone, main: main, path: normalized)
            if let entries = backupCandidates(worktree: normalized) {
                preview.backup = entries
            } else {
                preview.blockers.append("无法读取未跟踪文件清单（git ls-files 失败），已拦截")
            }
            preview.steps = stepsForBackup(preview.backup) + [
                "记录远端 \(clone.remoteURL ?? "-")、分支 \(main.branch ?? "-")、HEAD \(main.head?.prefix(10) ?? "-")",
                (engine.config.deletionMode == .trash ? "移入废纸篓：" : "直接删除：") + PathUtil.display(path),
                "需要时重新 clone：git clone --depth 1 --branch \(main.branch ?? "<branch>") \(clone.remoteURL ?? "<url>")，再解压备份包"
            ]

        case .slimClone(let commonDir, let path):
            guard let clone = freshClone(commonDir), let main = clone.main else {
                preview.blockers.append("无法读取仓库信息")
                return preview
            }
            let normalized = PathUtil.normalize(path)
            appendProtectedBlocker(&preview, path: normalized)
            if normalized != PathUtil.normalize(clone.mainWorktree ?? "") {
                preview.blockers.append("只能按主工作区瘦身仓库，当前目标是 \(PathUtil.display(normalized))")
            }
            preview.blockers += clone.slimBlockers
            appendDeleteCloneChecks(&preview, clone: clone, main: main, path: normalized)
            var remoteBranch: String?
            if preview.blockers.isEmpty, let branch = main.branch {
                let selection = selectSlimRemoteBranch(clone: clone, worktree: normalized, branch: branch, head: main.head)
                remoteBranch = selection.name
                if let message = selection.error { preview.blockers.append(message) }
            } else if main.branch == nil {
                preview.blockers.append("主工作区不在分支上，无法瘦身")
            }
            // depth=1 后 .git 约为当前检出内容压缩后的大小，按工作区的 35% 粗估。
            let estimatedGitAfter = Int64(Double(main.bytes) * 0.35)
            preview.estimatedBytes = max(0, clone.gitDirBytes - estimatedGitAfter)
            if let entries = backupCandidates(worktree: normalized) {
                preview.backup = entries
            } else {
                preview.blockers.append("无法读取未跟踪文件清单（git ls-files 失败），已拦截")
            }
            preview.warnings.append("会丢弃本地的全部历史提交、其他分支、reflog；之后需要历史时用 git fetch --unshallow")
            if engine.config.deletionMode == .trash {
                preview.warnings.append("当前删除方式是移入废纸篓：旧仓库进废纸篓后要清空才会真正释放 \(Format.bytes(clone.totalBytes))")
            }
            preview.steps = stepsForBackup(preview.backup) + [
                "git clone --depth 1 --single-branch --no-tags --branch \(remoteBranch ?? "<branch>") \(clone.remoteURL ?? "<url>") 到同级临时目录",
                "复制 .git/info/exclude、自定义 hooks、其他 remote、本地 user 配置",
                "把备份包解压回新工作区（不覆盖已被跟踪的文件）",
                "校验新仓库后交换目录：原目录改名为 .msm-old-*，新目录放回原位置",
                (engine.config.deletionMode == .trash ? "旧仓库移入废纸篓" : "删除旧仓库")
            ]
        }
        return preview
    }

    // MARK: - 执行前检查

    private func appendProtectedBlocker(_ preview: inout GitActionPreview, path: String) {
        if let hit = ProtectedPaths(config: engine.config).protectingPath(for: path) {
            preview.blockers.append("受保护：\(hit)")
        }
    }

    /// 索引里被 skip-worktree / assume-unchanged 标记的文件，git status 看不见，但删除或重克隆会覆盖它们。
    private func appendHiddenIndexBlocker(_ preview: inout GitActionPreview, worktree: String) {
        guard FileStat.exists(worktree) else { return }
        let result = GitRunner(workTree: worktree).run(["ls-files", "-v", "-z"], timeout: 300)
        guard result.succeeded else {
            preview.blockers.append("无法读取 git 索引（git ls-files -v 失败），已拦截")
            return
        }
        // 小写标记是 assume-unchanged，一律视为可能藏着修改；S 是 skip-worktree，
        // sparse-checkout 下未检出的文件也带 S，只有磁盘上确实存在时才说明藏着本地内容。
        let count = result.output.split(separator: "\0", omittingEmptySubsequences: true).filter { record in
            guard let tag = record.first else { return false }
            if tag.isLowercase { return true }
            guard tag == "S", record.count > 2 else { return false }
            return FileStat.exists(PathUtil.join(worktree, String(record.dropFirst(2))))
        }.count
        if count > 0 {
            preview.blockers.append("有 \(count) 个文件被 skip-worktree / assume-unchanged 隐藏，执行会覆盖本地修改")
        }
    }

    private func appendNestedRepoBlocker(_ preview: inout GitActionPreview, path: String) {
        guard FileStat.lstat(path)?.isDirectory == true else { return }
        var nested = Set<String>()
        if (try? engine.cache.node(path: path)) != nil {
            for entry in (try? engine.cache.flaggedNodes(.gitRoot)) ?? [] where PathUtil.isAncestor(path, of: entry.path) {
                nested.insert(entry.path)
            }
        }
        // 缓存里没有（或缓存建立后新建的）嵌套仓库只能现场遍历确认，避免把别人的仓库一起删掉。
        if nested.isEmpty {
            guard let scanned = try? TreeScanner(options: ScanOptions(skipPaths: [path + "/.git"])).scan(path: path) else {
                preview.blockers.append("无法确认 \(PathUtil.display(path)) 下是否有嵌套仓库，已拦截")
                return
            }
            collectNestedRepos(scanned, base: path, into: &nested)
        }
        guard !nested.isEmpty else { return }
        let listed = nested.sorted().prefix(3).map(PathUtil.display).joined(separator: "、")
        preview.blockers.append("工作区里有 \(nested.count) 个嵌套 git 仓库（\(listed)），请先单独处理")
    }

    private func collectNestedRepos(_ node: ScanNode, base: String, into result: inout Set<String>) {
        for child in node.children where child.name != ".git" {
            let childPath = PathUtil.join(base, child.name)
            if child.flags.contains(.gitRoot) { result.insert(childPath) }
            collectNestedRepos(child, base: childPath, into: &result)
        }
    }

    /// 删除/瘦身时把本机其它仓库的 alternates 一起检查：它们借用的对象就在这个 .git 里。
    private func alternatesBlocker(targetCommonDir: String) -> String? {
        guard let targetObjects = FileStat.realPath(targetCommonDir + "/objects").map(PathUtil.normalize) else {
            return "无法解析 \(PathUtil.display(targetCommonDir)) 的对象目录，已拦截"
        }
        var borrowers: [String] = []
        for commonDir in knownCommonDirs() where PathUtil.normalize(commonDir) != PathUtil.normalize(targetCommonDir) {
            guard let text = try? String(contentsOfFile: commonDir + "/objects/info/alternates", encoding: .utf8) else { continue }
            let objectsDir = commonDir + "/objects"
            for line in text.split(separator: "\n") {
                let raw = line.trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty else { continue }
                let absolute = raw.hasPrefix("/") ? PathUtil.normalize(raw) : PathUtil.normalize(objectsDir + "/" + raw)
                let resolved = FileStat.realPath(absolute).map(PathUtil.normalize)
                if resolved == targetObjects || (resolved == nil && absolute == targetObjects) {
                    borrowers.append(commonDir)
                    break
                }
            }
        }
        guard !borrowers.isEmpty else { return nil }
        let listed = borrowers.sorted().prefix(3).map(PathUtil.display).joined(separator: "、")
        return "有 \(borrowers.count) 个仓库通过 alternates 借用这里的对象（\(listed)），删除后它们会损坏"
    }

    private func knownCommonDirs() -> Set<String> {
        var result = Set<String>()
        for entry in (try? engine.cache.flaggedNodes(.gitRoot)) ?? [] {
            let dotGit = entry.path + "/.git"
            if FileStat.lstat(dotGit)?.isDirectory == true {
                result.insert(dotGit)
                continue
            }
            guard let pointer = GitFiles.gitdirPointer(of: entry.path) else { continue }
            if let range = pointer.range(of: "/worktrees/", options: .backwards) {
                result.insert(String(pointer[..<range.lowerBound]))
            } else if !pointer.contains("/modules/") {
                // --separate-git-dir 或 submodule 外部的 .git 文件，指针本身就是共享目录。
                result.insert(pointer)
            }
            // /modules/ 是 submodule，不单独当作一个可删除的 clone。
        }
        for clone in inventory.cachedInventory()?.allClones ?? [] {
            result.insert(clone.commonDir)
        }
        return result.filter { FileStat.exists($0 + "/HEAD") }
    }

    /// 缓存里的 .git 链接指向某个登记，但该登记对应的路径不在 worktree list 里，说明目录被挪走了。
    private func cachedMovedRegistrations(commonDir: String, listing: [GitInventoryService.WorktreeListing]) -> [String: String] {
        let listed = Set(listing.map(\.path))
        var result: [String: String] = [:]
        for entry in (try? engine.cache.flaggedNodes(.gitLink)) ?? [] {
            guard let pointer = GitFiles.gitdirPointer(of: entry.path),
                  let range = pointer.range(of: "/worktrees/", options: .backwards) else { continue }
            let owner = PathUtil.normalize(String(pointer[..<range.lowerBound]))
            guard owner == PathUtil.normalize(commonDir) else { continue }
            let name = String(pointer[range.upperBound...])
            guard !name.isEmpty, !name.contains("/") else { continue }
            if !listed.contains(PathUtil.normalize(entry.path)) { result[name] = entry.path }
        }
        return result
    }

    private func appendDeleteCloneChecks(_ preview: inout GitActionPreview, clone: GitClone, main: GitWorktree, path: String) {
        if main.exists { appendHiddenIndexBlocker(&preview, worktree: path) }
        appendNestedRepoBlocker(&preview, path: path)
        if let message = alternatesBlocker(targetCommonDir: clone.commonDir) {
            preview.blockers.append(message)
        }
        let moved = cachedMovedRegistrations(commonDir: clone.commonDir, listing: inventory.listWorktrees(commonDir: clone.commonDir))
        if !moved.isEmpty {
            let listed = moved.values.sorted().prefix(3).map(PathUtil.display).joined(separator: "、")
            preview.blockers.append("有 \(moved.count) 个 worktree 登记指向已移动的目录（\(listed)），可能还有内容没备份")
        }
        preview.blockers += remoteBlockers(clone: clone)
    }

    /// 远端可能只是本地路径或已经删除；删仓库前必须确认本地所有引用在远端都还找得到。
    private func remoteBlockers(clone: GitClone) -> [String] {
        guard let url = clone.remoteURL, !url.isEmpty else { return [] }
        var blockers: [String] = []
        if let local = localRemotePath(url) {
            let result = Shell.run(
                "git", ["--git-dir=" + local, "rev-parse", "--is-bare-repository"],
                environment: ["GIT_TERMINAL_PROMPT": "0"], timeout: 60
            )
            if !result.succeeded || result.trimmedOutput != "true" {
                blockers.append("远端是本机的另一个工作区（\(PathUtil.display(local))），删除后无法再从它克隆")
            }
        }
        let remote = Shell.run("git", ["ls-remote", url], environment: ["GIT_TERMINAL_PROMPT": "0"], timeout: 120)
        guard remote.succeeded else { return blockers + ["无法连接远端核实，已拦截"] }
        let shas = remote.output.split(separator: "\n").compactMap { line -> String? in
            line.split(whereSeparator: { $0 == "\t" || $0 == " " }).first.map(String.init)
        }
        let input = shas.map { "^" + $0 }.joined(separator: "\n") + (shas.isEmpty ? "" : "\n")
        let result = GitRunner(gitDir: clone.commonDir).run(
            ["rev-list", "--count", "--ignore-missing", "--exclude=refs/stash", "--all", "--stdin"],
            timeout: 180, stdin: Data(input.utf8)
        )
        guard result.succeeded, let count = Int(result.trimmedOutput) else {
            return blockers + ["无法核实远端已有的提交，已拦截"]
        }
        if count > 0 {
            blockers.append("有 \(count) 个提交在远端找不到（已用 ls-remote 核实）；如果远端只是比本地新，先 git fetch 再试")
        }
        return blockers
    }

    private func localRemotePath(_ url: String) -> String? {
        if url.hasPrefix("/") { return PathUtil.normalize(url) }
        guard url.hasPrefix("file://") else { return nil }
        var value = String(url.dropFirst("file://".count))
        if !value.hasPrefix("/") {
            guard let slash = value.firstIndex(of: "/") else { return nil }
            value = String(value[slash...])
        }
        return PathUtil.normalize(value)
    }

    private func selectSlimRemoteBranch(clone: GitClone, worktree: String, branch: String, head: String?) -> (name: String?, error: String?) {
        guard let url = clone.remoteURL else { return (nil, "没有远端，无法瘦身") }
        let remote = Shell.run("git", ["ls-remote", "--heads", url], environment: ["GIT_TERMINAL_PROMPT": "0"], timeout: 120)
        guard remote.succeeded else { return (nil, "无法读取远端分支，已拦截") }
        var shaByName: [String: String] = [:]
        for line in remote.output.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[1].hasPrefix("refs/heads/") else { continue }
            shaByName[String(parts[1].dropFirst("refs/heads/".count))] = parts[0]
        }
        guard let head, !head.isEmpty else { return (nil, "无法确认本地 HEAD，已拦截") }
        var candidates: [String] = []
        if let upstream = upstreamName(worktree: worktree, branch: branch, remoteName: clone.remoteName ?? "origin") {
            candidates.append(upstream)
        }
        candidates.append(branch)
        candidates.append(contentsOf: shaByName.keys.sorted())
        for name in candidates where !name.isEmpty {
            if shaByName[name] == head { return (name, nil) }
        }
        return (nil, "本地 HEAD 与远端任何分支的最新提交都不一致，先 push/pull 让它们一致")
    }

    private func upstreamName(worktree: String, branch: String, remoteName: String) -> String? {
        guard let upstream = GitRunner(workTree: worktree).output(["rev-parse", "--abbrev-ref", branch + "@{upstream}"]),
              upstream.hasPrefix(remoteName + "/") else { return nil }
        return String(upstream.dropFirst(remoteName.count + 1))
    }

    private func stepsForBackup(_ entries: [BackupEntry]) -> [String] {
        let included = entries.filter(\.included)
        guard !included.isEmpty else { return ["没有需要备份的未跟踪文件"] }
        let bytes = included.reduce(0) { $0 + $1.bytes }
        return ["备份 \(included.count) 个未跟踪/本地配置条目（\(Format.bytes(bytes))）到 \(PathUtil.display(engine.paths.gitBackups))"]
    }

    // MARK: - 执行

    func execute(_ operation: GitOperation, mode: DeletionMode, progress: (String) -> Void) -> GitActionOutcome {
        let includeRefs: Bool
        switch operation {
        case .removeWorktree: includeRefs = false
        case .deleteClone, .slimClone: includeRefs = true
        case .pruneWorktrees: includeRefs = false
        }
        var startFingerprint: String?
        if case .pruneWorktrees = operation {
            startFingerprint = nil
        } else {
            guard let value = fingerprint(worktree: operation.path, includeRefs: includeRefs) else {
                return GitActionOutcome(action: operation.kind, bytesBefore: 0, bytesAfter: 0, status: .skipped, message: "无法读取仓库状态（执行前检查失败），已拦截", detail: nil)
            }
            startFingerprint = value
        }
        let check = preview(operation)
        guard check.canExecute else {
            return GitActionOutcome(action: operation.kind, bytesBefore: 0, bytesAfter: 0, status: .skipped, message: check.blockers.joined(separator: "；"), detail: nil)
        }
        switch operation {
        case .pruneWorktrees(let commonDir):
            return pruneWorktrees(commonDir: commonDir)
        case .removeWorktree(let commonDir, let path):
            return removeWorktree(
                commonDir: commonDir, path: path, mode: mode, backup: check.backup,
                startFingerprint: startFingerprint, progress: progress
            )
        case .deleteClone(let commonDir, let path):
            return deleteClone(
                commonDir: commonDir, path: path, mode: mode, backup: check.backup,
                startFingerprint: startFingerprint, progress: progress
            )
        case .slimClone(let commonDir, let path):
            return slimClone(
                commonDir: commonDir, path: path, mode: mode, backup: check.backup,
                startFingerprint: startFingerprint, progress: progress
            )
        }
    }

    /// 只逐条删除安全检查通过的登记，不再用 git worktree prune 一次性清空。
    private func pruneWorktrees(commonDir: String) -> GitActionOutcome {
        let listing = inventory.listWorktrees(commonDir: commonDir)
        guard !listing.isEmpty, let clone = freshClone(commonDir) else {
            return GitActionOutcome(action: "prune", bytesBefore: 0, bytesAfter: 0, status: .failed, message: "无法读取仓库信息", detail: nil)
        }
        let moved = cachedMovedRegistrations(commonDir: commonDir, listing: listing)
        let adminBase = commonDir + "/worktrees"
        let before = FileStat.exists(adminBase) ? engine.sizeOf(adminBase, preferCache: false).bytes : 0
        var removed: [String] = []
        var skipped: [String] = []
        for worktree in clone.prunableWorktrees {
            let name = worktree.adminName ?? PathUtil.lastComponent(worktree.path)
            if worktree.locked {
                skipped.append("\(name)：已被 git worktree lock 锁定")
                continue
            }
            if worktree.adminName.flatMap({ moved[$0] }) != nil {
                skipped.append("\(name)：目录已被移动到别处，登记保留")
                continue
            }
            if worktree.detached {
                guard let orphan = worktree.orphanCommits, orphan == 0 else {
                    skipped.append("\(name)：detached HEAD 上有独有提交或无法确认")
                    continue
                }
            }
            guard let adminName = worktree.adminName else {
                skipped.append("\(name)：找不到对应的登记目录")
                continue
            }
            let adminDir = commonDir + "/worktrees/" + adminName
            guard FileStat.exists(adminDir) else {
                skipped.append("\(name)：登记目录不存在")
                continue
            }
            do {
                try FileManager.default.removeItem(atPath: adminDir)
                removed.append(name)
            } catch {
                skipped.append("\(name)：删除失败 \(error.localizedDescription)")
            }
        }
        let after = FileStat.exists(adminBase) ? engine.sizeOf(adminBase, preferCache: false).bytes : 0
        let lines = (removed.isEmpty ? [] : ["已删除登记：" + removed.joined(separator: "、")])
            + (skipped.isEmpty ? [] : ["已跳过："]) + skipped.map { "  " + $0 }
        return GitActionOutcome(
            action: "prune", bytesBefore: before, bytesAfter: after,
            status: removed.isEmpty ? .skipped : .succeeded,
            message: removed.isEmpty ? "没有可以安全删除的登记" : nil,
            detail: lines.isEmpty ? nil : lines.joined(separator: "\n")
        )
    }

    private func removeWorktree(
        commonDir: String, path: String, mode: DeletionMode, backup: [BackupEntry],
        startFingerprint: String?, progress: (String) -> Void
    ) -> GitActionOutcome {
        guard let worktree = freshWorktree(commonDir: commonDir, path: path) else {
            return GitActionOutcome(action: "remove-worktree", bytesBefore: 0, bytesAfter: 0, status: .failed, message: "worktree 不存在", detail: nil)
        }
        let before = worktree.bytes + worktree.adminBytes
        var archive: String?
        if worktree.exists, backup.contains(where: \.included) {
            progress("备份未跟踪文件")
            guard let created = createBackup(worktree: path, entries: backup, label: "worktree") else {
                return GitActionOutcome(action: "remove-worktree", bytesBefore: before, bytesAfter: before, status: .failed, message: "备份失败，未删除", detail: nil)
            }
            archive = created
        }
        guard let startFingerprint, fingerprint(worktree: path, includeRefs: false) == startFingerprint else {
            return GitActionOutcome(
                action: "remove-worktree", bytesBefore: before, bytesAfter: before, status: .skipped,
                message: "执行期间仓库有变化，已中止", detail: nil
            )
        }
        progress("移除 worktree")
        let git = GitRunner(gitDir: commonDir)
        var message: String?
        if worktree.exists {
            if mode == .trash {
                do {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
                } catch {
                    message = error.localizedDescription
                }
                if message == nil, let adminName = worktree.adminName {
                    let adminDir = commonDir + "/worktrees/" + adminName
                    do {
                        if FileStat.exists(adminDir) { try FileManager.default.removeItem(atPath: adminDir) }
                    } catch {
                        message = "目录已移入废纸篓，但删除 worktree 登记失败：\(error.localizedDescription)"
                    }
                }
            } else {
                let result = git.run(["worktree", "remove", "--force", path], timeout: 600)
                if !result.succeeded { message = result.errorOutput }
            }
        } else if let adminName = worktree.adminName {
            let adminDir = commonDir + "/worktrees/" + adminName
            do {
                if FileStat.exists(adminDir) { try FileManager.default.removeItem(atPath: adminDir) }
            } catch {
                message = "删除 worktree 登记失败：\(error.localizedDescription)"
            }
        }
        let adminLeft = worktree.adminName.map { commonDir + "/worktrees/" + $0 }.map { FileStat.exists($0) ? engine.sizeOf($0, preferCache: false).bytes : 0 } ?? 0
        let after = (FileStat.exists(path) ? engine.sizeOf(path, preferCache: false).bytes : 0) + adminLeft
        if !FileStat.exists(path), let id = try? engine.cache.nodeID(for: path) { try? engine.cache.removeSubtree(id: id) }
        return GitActionOutcome(
            action: mode == .trash ? "trash" : "delete", bytesBefore: before, bytesAfter: after,
            status: message == nil && !FileStat.exists(path) ? .succeeded : .failed, message: message,
            detail: detailJSON(["branch": worktree.branch ?? "", "head": worktree.head ?? "", "backup": archive ?? ""])
        )
    }

    private func deleteClone(
        commonDir: String, path: String, mode: DeletionMode, backup: [BackupEntry],
        startFingerprint: String?, progress: (String) -> Void
    ) -> GitActionOutcome {
        guard let clone = freshClone(commonDir), let main = clone.main else {
            return GitActionOutcome(action: "delete-clone", bytesBefore: 0, bytesAfter: 0, status: .failed, message: "无法读取仓库", detail: nil)
        }
        let before = main.bytes + clone.gitDirBytes
        var archive: String?
        if backup.contains(where: \.included) {
            progress("备份未跟踪文件")
            guard let created = createBackup(worktree: path, entries: backup, label: "clone") else {
                return GitActionOutcome(action: "delete-clone", bytesBefore: before, bytesAfter: before, status: .failed, message: "备份失败，未删除", detail: nil)
            }
            archive = created
        }
        guard let startFingerprint, fingerprint(worktree: path, includeRefs: true) == startFingerprint else {
            return GitActionOutcome(
                action: "delete-clone", bytesBefore: before, bytesAfter: before, status: .skipped,
                message: "执行期间仓库有变化，已中止", detail: nil
            )
        }
        progress(mode == .trash ? "移入废纸篓" : "删除")
        var message: String?
        do {
            if mode == .trash {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            } else {
                try FileManager.default.removeItem(atPath: path)
            }
        } catch {
            message = error.localizedDescription
        }
        let after = FileStat.exists(path) ? engine.sizeOf(path, preferCache: false).bytes : 0
        if !FileStat.exists(path), let id = try? engine.cache.nodeID(for: path) { try? engine.cache.removeSubtree(id: id) }
        return GitActionOutcome(
            action: mode.rawValue, bytesBefore: before, bytesAfter: after, status: message == nil ? .succeeded : .failed, message: message,
            detail: detailJSON(["remote": clone.remoteURL ?? "", "branch": main.branch ?? "", "head": main.head ?? "", "backup": archive ?? ""])
        )
    }

    private func slimClone(
        commonDir: String, path: String, mode: DeletionMode, backup: [BackupEntry],
        startFingerprint: String?, progress: (String) -> Void
    ) -> GitActionOutcome {
        guard let clone = freshClone(commonDir), let main = clone.main, let branch = main.branch, let url = clone.remoteURL else {
            return GitActionOutcome(action: "slim-clone", bytesBefore: 0, bytesAfter: 0, status: .failed, message: "无法确定远端分支", detail: nil)
        }
        let selection = selectSlimRemoteBranch(clone: clone, worktree: path, branch: branch, head: main.head)
        guard let remoteBranch = selection.name else {
            return GitActionOutcome(action: "slim-clone", bytesBefore: 0, bytesAfter: 0, status: .failed, message: selection.error ?? "无法确定远端分支", detail: nil)
        }
        let before = main.bytes + clone.gitDirBytes
        func fail(_ message: String, cleanup: String? = nil) -> GitActionOutcome {
            if let cleanup { try? FileManager.default.removeItem(atPath: cleanup) }
            return GitActionOutcome(action: "slim-clone", bytesBefore: before, bytesAfter: before, status: .failed, message: message, detail: nil)
        }

        var archive: String?
        if backup.contains(where: \.included) {
            progress("备份未跟踪文件")
            guard let created = createBackup(worktree: path, entries: backup, label: "slim") else { return fail("备份失败，未做任何改动") }
            archive = created
        }

        let stamp = Self.stamp()
        let fresh = path + ".msm-slim-" + stamp
        progress("depth=1 克隆 \(remoteBranch)")
        let cloneResult = Shell.run(
            "git", ["clone", "--depth", "1", "--single-branch", "--no-tags", "--branch", remoteBranch, url, fresh],
            environment: ["GIT_TERMINAL_PROMPT": "0"], timeout: 7200
        )
        guard cloneResult.succeeded else { return fail("克隆失败：\(cloneResult.errorOutput.suffix(500))", cleanup: fresh) }

        let newGit = GitRunner(workTree: fresh)
        if branch != remoteBranch {
            let renamed = newGit.run(["branch", "-m", remoteBranch, branch])
            if !renamed.succeeded { return fail("无法恢复本地分支名 \(branch)：\(renamed.errorOutput.prefix(300))", cleanup: fresh) }
        }
        let upstream = newGit.run(["branch", "--set-upstream-to=origin/" + remoteBranch, branch])
        if !upstream.succeeded { return fail("无法设置 upstream 到 origin/\(remoteBranch)：\(upstream.errorOutput.prefix(300))", cleanup: fresh) }
        progress("迁移本地配置")
        migrateLocalConfig(from: commonDir, oldWorktree: path, to: fresh, clone: clone)

        if let archive {
            progress("恢复未跟踪文件")
            let restore = Shell.run("tar", ["-xzkf", archive, "-C", fresh], timeout: 3600)
            if !restore.succeeded, !restore.errorOutput.contains("Already exists") {
                return fail("恢复备份失败：\(restore.errorOutput.suffix(300))", cleanup: fresh)
            }
        }

        guard let clonedHead = newGit.output(["rev-parse", "HEAD"]), clonedHead == main.head else {
            return fail("新克隆的 HEAD 与原仓库不一致，已中止", cleanup: fresh)
        }
        guard newGit.run(["status", "--porcelain"], timeout: 600).succeeded else {
            return fail("新仓库校验失败, 已中止", cleanup: fresh)
        }
        guard let startFingerprint, fingerprint(worktree: path, includeRefs: true) == startFingerprint else {
            return fail("执行期间仓库有变化，已中止", cleanup: fresh)
        }

        progress("替换目录")
        let old = path + ".msm-old-" + stamp
        do {
            try FileManager.default.moveItem(atPath: path, toPath: old)
        } catch {
            return fail("无法移动原目录：\(error.localizedDescription)", cleanup: fresh)
        }
        do {
            try FileManager.default.moveItem(atPath: fresh, toPath: path)
        } catch {
            let moveError = error.localizedDescription
            do {
                try FileManager.default.moveItem(atPath: old, toPath: path)
            } catch {
                return fail("无法放回新目录，旧仓库仍在 \(PathUtil.display(old))，挪回去也失败：\(moveError)；\(error.localizedDescription)", cleanup: fresh)
            }
            return fail("无法放回新目录，已还原：\(moveError)", cleanup: fresh)
        }

        progress(mode == .trash ? "旧仓库移入废纸篓" : "删除旧仓库")
        var message: String?
        do {
            if mode == .trash {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: old), resultingItemURL: nil)
            } else {
                try FileManager.default.removeItem(atPath: old)
            }
        } catch {
            message = "新仓库已就位，但旧目录 \(PathUtil.display(old)) 清理失败：\(error.localizedDescription)"
        }
        let after = engine.sizeOf(path, preferCache: false).bytes
        return GitActionOutcome(
            action: "slim-" + mode.rawValue, bytesBefore: before, bytesAfter: after, status: message == nil ? .succeeded : .failed, message: message,
            detail: detailJSON(["remote": url, "branch": branch, "remoteBranch": remoteBranch, "oldHead": main.head ?? "", "backup": archive ?? ""])
        )
    }

    // MARK: - 辅助

    func freshClone(_ commonDir: String) -> GitClone? {
        let listing = inventory.listWorktrees(commonDir: commonDir)
        guard !listing.isEmpty else { return nil }
        let known = Set(((try? engine.cache.flaggedNodes(.gitRoot)) ?? []).map(\.path)).union(listing.map(\.path))
        return inventory.inspectClone(commonDir: commonDir, listing: listing, allWorktreePaths: known)
    }

    func freshWorktree(commonDir: String, path: String) -> GitWorktree? {
        let listing = inventory.listWorktrees(commonDir: commonDir)
        guard let index = listing.firstIndex(where: { $0.path == PathUtil.normalize(path) }) else { return nil }
        let known = Set(((try? engine.cache.flaggedNodes(.gitRoot)) ?? []).map(\.path)).union(listing.map(\.path))
        return inventory.inspectWorktree(
            listing[index], isMain: index == 0, commonDir: commonDir,
            adminName: GitFiles.adminNames(commonDir: commonDir)[listing[index].path], allWorktreePaths: known
        )
    }

    /// HEAD、工作区状态（含 submodule 和全部未跟踪文件）以及可选的引用快照；任何一步失败都返回 nil。
    func fingerprint(worktree: String, includeRefs: Bool) -> String? {
        let git = GitRunner(workTree: worktree)
        guard let head = git.output(["rev-parse", "HEAD"]) else { return nil }
        let status = git.run(
            ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=none"], timeout: 180
        )
        guard status.succeeded else { return nil }
        var value = "HEAD\n" + head + "\nSTATUS\n" + status.output
        if includeRefs {
            let refs = git.run(["for-each-ref", "--format=%(objectname) %(refname)"], timeout: 120)
            guard refs.succeeded else { return nil }
            value += "\nREFS\n" + refs.output
        }
        return value
    }

    /// 列出删除前需要保留的未跟踪文件：未被忽略的全部保留；被忽略的只保留不可再生、体积小的（如 local.properties、.idea）。
    /// 任何一条 ls-files 失败都返回 nil，由 preview 拦截，避免把没列出来的本地文件直接删掉。
    public func backupCandidates(worktree: String) -> [BackupEntry]? {
        let git = GitRunner(workTree: worktree)
        var entries: [BackupEntry] = []
        guard let untracked = git.run(["ls-files", "--others", "--exclude-standard", "-z", "--directory"], timeout: 300).succeededOutput else {
            return nil
        }
        for relative in untracked.split(separator: "\0").map(String.init) where !relative.isEmpty {
            let bytes = engine.sizeOf(PathUtil.join(worktree, relative.hasSuffix("/") ? String(relative.dropLast()) : relative), preferCache: false).bytes
            entries.append(BackupEntry(path: relative, bytes: bytes, kind: "untracked", included: true, reason: "未跟踪文件"))
        }
        guard let ignored = git.run(["ls-files", "--others", "--ignored", "--exclude-standard", "--directory", "-z"], timeout: 300).succeededOutput else {
            return nil
        }
        for relative in ignored.split(separator: "\0").map(String.init) where !relative.isEmpty {
            let trimmed = relative.hasSuffix("/") ? String(relative.dropLast()) : relative
            let name = PathUtil.lastComponent(trimmed)
            if Self.regenerableNames.contains(name) || Self.regenerableNames.contains(trimmed) {
                let cached = (try? engine.cache.node(path: PathUtil.join(worktree, trimmed)))?.totalBytes ?? 0
                entries.append(BackupEntry(path: relative, bytes: cached, kind: "ignored", included: false, reason: "可再生成的构建产物/依赖"))
                continue
            }
            let bytes = engine.sizeOf(PathUtil.join(worktree, trimmed), preferCache: false).bytes
            if bytes > Self.ignoredBackupLimit {
                entries.append(BackupEntry(path: relative, bytes: bytes, kind: "ignored", included: false, reason: "被忽略且超过 \(Format.bytes(Self.ignoredBackupLimit))，按可再生成处理"))
            } else {
                entries.append(BackupEntry(path: relative, bytes: bytes, kind: "ignored", included: true, reason: "被忽略的本地文件（配置等）"))
            }
        }
        return entries.sorted { $0.bytes > $1.bytes }
    }

    /// 打包到 git-backups/<名称>-<时间>.tar.gz，旁边写一份 JSON 清单；返回包路径。
    func createBackup(worktree: String, entries: [BackupEntry], label: String) -> String? {
        let included = entries.filter(\.included)
        guard !included.isEmpty else { return nil }
        try? engine.paths.ensureExists()
        let prefix = engine.paths.gitBackups + "/" + PathUtil.lastComponent(worktree) + "-" + label + "-" + Self.stamp()
        var base = prefix
        // 同一秒内对同名目录做两次备份时，仅靠时间戳会互相覆盖；加随机后缀并确认三个文件都不存在。
        for _ in 0..<16 {
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
            base = prefix + "-" + suffix
            if !FileStat.exists(base + ".list"), !FileStat.exists(base + ".tar.gz"), !FileStat.exists(base + ".json") { break }
        }
        guard !FileStat.exists(base + ".list"), !FileStat.exists(base + ".tar.gz"), !FileStat.exists(base + ".json") else { return nil }
        let listFile = base + ".list"
        let archive = base + ".tar.gz"
        let list = included.map { $0.path.hasSuffix("/") ? String($0.path.dropLast()) : $0.path }.joined(separator: "\0")
        guard FileManager.default.createFile(atPath: listFile, contents: Data(list.utf8)) else { return nil }
        defer { try? FileManager.default.removeItem(atPath: listFile) }
        let result = Shell.run("tar", ["-czf", archive, "-C", worktree, "--null", "-T", listFile], timeout: 3600)
        guard result.succeeded, FileStat.exists(archive) else { return nil }
        let manifest: [String: Any] = [
            "source": worktree,
            "createdAt": ISO8601DateFormatter().string(from: Date()),
            "entries": included.map { ["path": $0.path, "bytes": $0.bytes, "kind": $0.kind] },
            "restore": "tar -xzkf \(archive) -C <新工作区>"
        ]
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: base + ".json"))
        }
        return archive
    }

    private func migrateLocalConfig(from commonDir: String, oldWorktree: String, to fresh: String, clone: GitClone) {
        let newGitDir = fresh + "/.git"
        let fm = FileManager.default
        let exclude = commonDir + "/info/exclude"
        if fm.fileExists(atPath: exclude) {
            try? fm.createDirectory(atPath: newGitDir + "/info", withIntermediateDirectories: true)
            try? fm.removeItem(atPath: newGitDir + "/info/exclude")
            try? fm.copyItem(atPath: exclude, toPath: newGitDir + "/info/exclude")
        }
        for hook in (try? fm.contentsOfDirectory(atPath: commonDir + "/hooks")) ?? [] where !hook.hasSuffix(".sample") {
            try? fm.removeItem(atPath: newGitDir + "/hooks/" + hook)
            try? fm.copyItem(atPath: commonDir + "/hooks/" + hook, toPath: newGitDir + "/hooks/" + hook)
        }
        let newGit = GitRunner(workTree: fresh)
        for (name, url) in clone.otherRemotes {
            _ = newGit.run(["remote", "add", name, url])
        }
        let oldGit = GitRunner(gitDir: commonDir)
        for key in ["user.name", "user.email", "remote.\(clone.remoteName ?? "origin").pushurl", "core.hooksPath"] {
            if let value = oldGit.output(["config", "--local", "--get", key]), !value.isEmpty {
                _ = newGit.run(["config", "--local", key, value])
            }
        }
    }

    private func detailJSON(_ values: [String: String]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: values.filter { !$0.value.isEmpty }, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

extension ProcessResult {
    var succeededOutput: String? { succeeded ? output : nil }
}
