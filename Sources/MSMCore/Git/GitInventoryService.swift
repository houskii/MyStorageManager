import Foundation

/// git 资产盘点：从扫描缓存里找到所有工作区，归并到共享的 .git（clone），
/// 再用 git worktree list 补齐缓存外的 worktree，最后按远端地址聚合。
public struct GitInventoryService {
    let engine: Engine

    init(engine: Engine) { self.engine = engine }

    var cacheFile: String { engine.paths.root + "/git-inventory.json" }

    public func cachedInventory() -> GitInventory? {
        guard let data = FileManager.default.contents(atPath: cacheFile) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(GitInventory.self, from: data)
    }

    func save(_ inventory: GitInventory) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(inventory) {
            try? data.write(to: URL(fileURLWithPath: cacheFile), options: .atomic)
        }
    }

    /// 从扫描缓存里找出所有 clone 的共享 .git 目录。
    public func discoverCommonDirs() -> [String] {
        var result = Set<String>()
        for entry in (try? engine.cache.flaggedNodes(.gitRoot)) ?? [] {
            if entry.node.nodeFlags.contains(.gitLink) {
                guard let pointer = GitFiles.gitdirPointer(of: entry.path) else { continue }
                if let range = pointer.range(of: "/worktrees/", options: .backwards) {
                    result.insert(String(pointer[..<range.lowerBound]))
                }
                // /modules/ 是 submodule，归属父仓库，不单独统计。
            } else {
                let dotGit = entry.path + "/.git"
                if FileStat.exists(dotGit + "/HEAD") { result.insert(dotGit) }
            }
        }
        for extra in engine.config.gitSearchRoots.map(PathUtil.normalize) where FileStat.exists(extra + "/.git/HEAD") {
            result.insert(extra + "/.git")
        }
        return result.filter { FileStat.exists($0 + "/HEAD") }.sorted()
    }

    public func refresh(progress: ((String) -> Void)? = nil) -> GitInventory {
        let started = Date()
        let commonDirs = discoverCommonDirs()
        let knownRoots = Set(((try? engine.cache.flaggedNodes(.gitRoot)) ?? []).map(\.path))
        var allWorktreePaths = knownRoots
        var listings: [String: [WorktreeListing]] = [:]
        for commonDir in commonDirs {
            let listing = listWorktrees(commonDir: commonDir)
            listings[commonDir] = listing
            allWorktreePaths.formUnion(listing.map(\.path))
        }

        let done = Locked(0)
        let clones = Locked([GitClone]())
        let limiter = DispatchSemaphore(value: 6)
        DispatchQueue.concurrentPerform(iterations: commonDirs.count) { index in
            limiter.wait()
            defer { limiter.signal() }
            let commonDir = commonDirs[index]
            let clone = inspectClone(commonDir: commonDir, listing: listings[commonDir] ?? [], allWorktreePaths: allWorktreePaths)
            clones.withValue { $0.append(clone) }
            let finished = done.withValue { value -> Int in
                value += 1
                return value
            }
            progress?("\(finished)/\(commonDirs.count) \(PathUtil.display(clone.mainWorktree ?? commonDir))")
        }

        let grouped = Dictionary(grouping: clones.withValue { $0 }, by: \.remoteKey)
        let groups = grouped.map { key, members in
            GitRemoteGroup(
                key: key,
                displayURL: members.compactMap(\.remoteURL).first ?? PathUtil.display(members.first?.mainWorktree ?? key),
                clones: members.sorted { $0.totalBytes > $1.totalBytes }
            )
        }.sorted { $0.totalBytes > $1.totalBytes }
        let inventory = GitInventory(generatedAt: Date(), groups: groups, durationSeconds: Date().timeIntervalSince(started))
        save(inventory)
        return inventory
    }

    struct WorktreeListing {
        var path: String
        var head: String?
        var branch: String?
        var detached = false
        var bare = false
        var locked = false
        var prunable = false
    }

    func listWorktrees(commonDir: String) -> [WorktreeListing] {
        guard let text = GitRunner(gitDir: commonDir).output(["worktree", "list", "--porcelain"]) else { return [] }
        var result: [WorktreeListing] = []
        var current: WorktreeListing?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("worktree ") {
                if let current { result.append(current) }
                current = WorktreeListing(path: PathUtil.normalize(String(line.dropFirst("worktree ".count))))
            } else if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst(5))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst(7))
                current?.branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            } else if line == "detached" {
                current?.detached = true
            } else if line == "bare" {
                current?.bare = true
            } else if line.hasPrefix("locked") {
                current?.locked = true
            } else if line.hasPrefix("prunable") {
                current?.prunable = true
            }
        }
        if let current { result.append(current) }
        return result
    }

    func inspectClone(commonDir: String, listing: [WorktreeListing], allWorktreePaths: Set<String>) -> GitClone {
        let git = GitRunner(gitDir: commonDir)
        var remotes: [String: String] = [:]
        if let text = git.output(["config", "--get-regexp", #"^remote\..*\.url$"#]) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { continue }
                let name = parts[0].dropFirst("remote.".count).dropLast(".url".count)
                remotes[String(name)] = parts[1]
            }
        }
        let remoteName = remotes["origin"] != nil ? "origin" : remotes.keys.sorted().first
        let remoteURL = remoteName.flatMap { remotes[$0] }
        let mainPath = listing.first.flatMap { $0.bare ? nil : $0.path }
        let remoteKey = remoteURL.map(GitURL.normalize) ?? "local:" + (mainPath ?? commonDir)

        var packBytes: Int64 = 0
        var looseBytes: Int64 = 0
        var garbageBytes: Int64 = 0
        if let text = git.output(["count-objects", "-v"]) {
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: ":").map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, let kib = Int64(parts[1]) else { continue }
                switch parts[0] {
                case "size-pack": packBytes = kib * 1024
                case "size": looseBytes = kib * 1024
                case "size-garbage": garbageBytes = kib * 1024
                default: break
                }
            }
        }

        // refs/stash 存在但 reflog 为空（例如刚被 gc）时仍至少按 1 个 stash 处理。
        let stash = git.output(["rev-parse", "--verify", "--quiet", "refs/stash"]) == nil
            ? 0
            : max(1, git.count(["rev-list", "--walk-reflogs", "--count", "refs/stash"]) ?? 0)
        let branchList = git.output(["for-each-ref", "--format=%(refname:short)", "refs/heads"])?.split(separator: "\n").map(String.init) ?? []
        // 覆盖分支、notes 等引用；stash 不算未推送。tag 本地无法判断是否在远端（发布 tag 常指向已删分支上的提交），
        // 这里不计入，删除/瘦身前由 GitActions 用 ls-remote 连同远端 tag 一起核实。
        let unpushed = git.count(["rev-list", "--count", "--exclude=refs/stash", "--exclude=refs/tags/*", "--all", "--not", "--remotes"], timeout: 180)
        var unpushedBranches: [String: Int] = [:]
        if let unpushed, unpushed > 0 {
            let recent = git.output(["for-each-ref", "--sort=-committerdate", "--count=40", "--format=%(refname:short)", "refs/heads"])?
                .split(separator: "\n").map(String.init) ?? []
            for branch in recent {
                if let count = git.count(["rev-list", "--count", "refs/heads/" + branch, "--not", "--remotes"], timeout: 60), count > 0 {
                    unpushedBranches[branch] = count
                }
            }
        }

        let adminNames = GitFiles.adminNames(commonDir: commonDir)
        let worktrees = listing.filter { !$0.bare }.enumerated().map { index, entry in
            inspectWorktree(entry, isMain: index == 0, commonDir: commonDir, adminName: adminNames[entry.path], allWorktreePaths: allWorktreePaths)
        }
        let lfsPath = commonDir + "/lfs"
        return GitClone(
            commonDir: commonDir,
            mainWorktree: mainPath,
            remoteName: remoteName,
            remoteURL: remoteURL,
            remoteKey: remoteKey,
            otherRemotes: remotes.filter { $0.key != remoteName },
            gitDirBytes: engine.sizeOf(commonDir).bytes,
            packBytes: packBytes,
            looseBytes: looseBytes,
            garbageBytes: garbageBytes,
            lfsBytes: FileStat.exists(lfsPath) ? engine.sizeOf(lfsPath).bytes : 0,
            shallow: FileStat.exists(commonDir + "/shallow"),
            partialFilter: remoteName.flatMap { git.output(["config", "--get", "remote.\($0).partialclonefilter"]) },
            localBranches: branchList.count,
            unpushedCommits: unpushed,
            unpushedBranches: unpushedBranches,
            stashCount: stash,
            hasSubmodules: mainPath.map { FileStat.exists($0 + "/.gitmodules") } ?? false,
            worktrees: worktrees,
            error: listing.isEmpty ? "git worktree list 失败" : nil
        )
    }

    func inspectWorktree(_ entry: WorktreeListing, isMain: Bool, commonDir: String, adminName: String?, allWorktreePaths: Set<String>) -> GitWorktree {
        let path = entry.path
        // git 标记 prunable（.git 链接丢失）的也按失效处理，即使目录还在。
        let exists = FileStat.lstat(path)?.isDirectory == true && !entry.prunable
        let adminDir = adminName.map { commonDir + "/worktrees/" + $0 }
        var worktree = GitWorktree(
            path: path, isMain: isMain, exists: exists, prunable: entry.prunable || !exists, locked: entry.locked,
            branch: entry.branch, head: entry.head, detached: entry.detached, bytes: 0, sizeFromCache: false,
            lastActivity: 0, lastCommit: 0, state: exists ? .unknown : .missing, modifiedCount: 0, untrackedCount: 0,
            unpushedOnHead: nil, orphanCommits: nil, adminName: adminName,
            adminBytes: adminDir.map { engine.sizeOf($0).bytes } ?? 0, statusError: nil,
            operationInProgress: nil, hasSubmodules: false
        )
        // 主工作区的管理目录就是 commonDir，linked worktree 才在 worktrees/<name> 下。
        worktree.operationInProgress = Self.operationInProgress(adminDir: isMain ? commonDir : adminDir)
        worktree.hasSubmodules = exists && FileStat.exists(path + "/.gitmodules")
        let reflog = adminDir.map { $0 + "/logs/HEAD" } ?? commonDir + "/logs/HEAD"
        guard exists else {
            worktree.lastActivity = GitFiles.mtime(reflog)
            if entry.detached, let head = entry.head {
                // 目录没了也要从共享仓库里确认 HEAD 上有没有独有提交，失败按未知处理。
                worktree.orphanCommits = GitRunner(gitDir: commonDir).count(
                    ["rev-list", "--count", head, "--not", "--branches", "--remotes"], timeout: 120
                )
                worktree.unpushedOnHead = worktree.orphanCommits
            }
            return worktree
        }

        let size = worktreeSize(path, allWorktreePaths: allWorktreePaths)
        worktree.bytes = size.bytes
        worktree.sizeFromCache = size.fromCache
        worktree.lastActivity = max(size.newest, GitFiles.mtime(reflog))

        let git = GitRunner(workTree: path)
        worktree.lastCommit = Int64(git.output(["log", "-1", "--format=%ct"]) ?? "") ?? 0
        let status = git.run(["status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none"], timeout: 180)
        if status.succeeded {
            let records = status.output.split(separator: "\0", omittingEmptySubsequences: true)
            var modified = 0
            var untracked = 0
            var skipNext = false
            for record in records {
                if skipNext { skipNext = false; continue }
                if record.hasPrefix("??") {
                    untracked += 1
                } else {
                    modified += 1
                    // 重命名记录后面跟着原路径。
                    if record.first == "R" || record.first == "C" { skipNext = true }
                }
            }
            worktree.modifiedCount = modified
            worktree.untrackedCount = untracked
            worktree.state = modified > 0 ? .dirty : (untracked > 0 ? .untrackedOnly : .clean)
        } else {
            worktree.statusError = status.timedOut ? "git status 超时" : String(status.errorOutput.prefix(300))
        }
        if entry.detached {
            worktree.orphanCommits = git.count(["rev-list", "--count", "HEAD", "--not", "--branches", "--remotes"], timeout: 120)
            worktree.unpushedOnHead = worktree.orphanCommits
        } else {
            worktree.unpushedOnHead = git.count(["rev-list", "--count", "HEAD", "--not", "--remotes"], timeout: 120)
        }
        return worktree
    }

    /// 管理目录里的这些文件和目录表示上一次操作没有结束；此时删除/迁移都会丢现场。
    static func operationInProgress(adminDir: String?) -> String? {
        guard let adminDir else { return nil }
        let markers: [(String, String)] = [
            ("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("MERGE_HEAD", "merge"),
            ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect")
        ]
        let found = markers.filter { FileStat.exists(adminDir + "/" + $0.0) }.map(\.1)
        return found.isEmpty ? nil : Set(found).sorted().joined(separator: "、")
    }

    /// 工作区大小 = 目录总量 - .git - 嵌套在里面的其他工作区。
    func worktreeSize(_ path: String, allWorktreePaths: Set<String>) -> (bytes: Int64, newest: Int64, fromCache: Bool) {
        let nested = allWorktreePaths.filter { PathUtil.isAncestor(path, of: $0) }
        let topNested = nested.filter { candidate in !nested.contains { PathUtil.isAncestor($0, of: candidate) } }
        let excluded = topNested.union([path + "/.git"])

        if let node = try? engine.cache.node(path: path) {
            var bytes = node.totalBytes
            for item in excluded {
                if let excludedNode = try? engine.cache.node(path: item) { bytes -= excludedNode.totalBytes }
            }
            var newest = node.mtime
            for child in (try? engine.cache.children(of: node.id)) ?? [] {
                let childPath = PathUtil.join(path, child.name)
                if excluded.contains(childPath) { continue }
                if excluded.contains(where: { PathUtil.isAncestor(childPath, of: $0) }) {
                    newest = max(newest, child.mtime)
                } else {
                    newest = max(newest, child.newest)
                }
            }
            return (max(0, bytes), newest, true)
        }
        guard let measured = TreeScanner.measure(path, skip: excluded) else { return (0, 0, false) }
        return (measured.bytes, measured.newest, false)
    }

    // MARK: - 仓库内子项状态

    /// 一次 `git status` 取回目录下每个直接子项的 git 状态，磁盘页名字后面的标签用。
    /// 已跟踪且无修改的子项不返回——界面不显示“已跟踪”。结果只按目录缓存，不参与全盘扫描。
    public func entryStatuses(in directory: String, repoRoot: String) -> [String: GitEntryStatus] {
        let dir = PathUtil.normalize(directory)
        let root = PathUtil.normalize(repoRoot)
        guard PathUtil.isSameOrAncestor(root, of: dir) else { return [:] }
        let relative: String
        if dir == root {
            relative = "."
        } else if let components = PathUtil.components(of: dir, under: root) {
            relative = components.joined(separator: "/")
        } else {
            return [:]
        }
        let status = GitRunner(workTree: root).run([
            "status", "--porcelain=v1", "-z", "--ignored=matching",
            "--untracked-files=normal", "--", relative
        ], timeout: 180)
        guard status.succeeded else { return [:] }

        var modified: [String: Int] = [:]
        var untracked = Set<String>()
        var ignored = Set<String>()
        var skipNext = false
        for record in status.output.split(separator: "\0", omittingEmptySubsequences: true) {
            if skipNext { skipNext = false; continue }
            let text = String(record)
            guard text.count >= 4 else { continue }
            let code = String(text.prefix(2))
            let rawPath = String(text.dropFirst(3))
            if code.hasPrefix("R") || code.hasPrefix("C") { skipNext = true }
            guard let child = directChild(of: rawPath, directory: dir, repoRoot: root) else { continue }
            switch code {
            case "??":
                untracked.insert(child)
            case "!!":
                ignored.insert(child)
            default:
                modified[child, default: 0] += 1
            }
        }

        var result: [String: GitEntryStatus] = [:]
        if FileStat.exists(dir + "/.git") {
            result[".git"] = GitEntryStatus(state: .repoData)
        }
        for child in Set(modified.keys).union(untracked).union(ignored) where child != ".git" {
            if let count = modified[child] {
                result[child] = GitEntryStatus(state: .modified, count: count)
            } else if ignored.contains(child) {
                result[child] = GitEntryStatus(state: .ignored)
            } else {
                result[child] = GitEntryStatus(state: .untracked)
            }
        }
        return result
    }

    /// `git check-ignore -v` 的来源，例如“.gitignore 第 3 行 build/”。只在右侧选中单项时调用。
    public func ignoreSource(path: String, repoRoot: String) -> String? {
        let result = GitRunner(workTree: PathUtil.normalize(repoRoot)).run(["check-ignore", "-v", "--", path], timeout: 30)
        guard result.succeeded, let line = result.trimmedOutput.split(separator: "\n").first else { return nil }
        let fields = line.split(separator: "\t", maxSplits: 1).map(String.init)
        guard let head = fields.first else { return nil }
        let parts = head.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, let lineNumber = Int(parts[1]) else { return nil }
        return "\(PathUtil.lastComponent(parts[0])) 第 \(lineNumber) 行 \(parts[2])"
    }

    /// 把 status 里的相对路径归到 directory 的直接子项；不在 directory 下时返回 nil。
    private func directChild(of rawPath: String, directory: String, repoRoot: String) -> String? {
        var path = rawPath
        if path.hasSuffix("/") { path.removeLast() }
        let prefix: String
        if directory == repoRoot {
            prefix = ""
        } else if let components = PathUtil.components(of: directory, under: repoRoot) {
            prefix = components.joined(separator: "/") + "/"
        } else {
            return nil
        }
        guard path.hasPrefix(prefix) else { return nil }
        let rest = path.dropFirst(prefix.count)
        guard let child = rest.split(separator: "/", omittingEmptySubsequences: true).first else { return nil }
        return String(child)
    }
}
