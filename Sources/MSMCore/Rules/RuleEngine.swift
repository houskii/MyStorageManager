import Darwin
import Foundation

public enum Decision: String, Codable, Sendable {
    case remove
    case keep
}

public struct RuleCandidate: Codable, Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    public var name: String
    public var bytes: Int64
    /// 子树内最新的修改时间，作为“最后使用”的近似。
    public var lastUsed: Int64
    public var family: String?
    public var version: String?
    public var decision: Decision
    public var reasons: [String]
    public var referencedBy: [String]
    public var sizeFromCache: Bool
}

public struct RuleEvaluation: Codable, Identifiable, Hashable, Sendable {
    public var id: String { rule.id }
    public var rule: CleanupRule
    public var candidates: [RuleCandidate]
    public var note: String?

    /// 官方命令类规则执行前无法知道能释放多少，候选里的大小只是相关目录的当前大小。
    public var reclaimableUnknown: Bool {
        if case .command = rule.target { return true }
        return false
    }

    public var reclaimableBytes: Int64 {
        reclaimableUnknown ? 0 : candidates.filter { $0.decision == .remove }.reduce(0) { $0 + $1.bytes }
    }
    public var keptBytes: Int64 { candidates.filter { $0.decision == .keep }.reduce(0) { $0 + $1.bytes } }
    public var totalBytes: Int64 { candidates.reduce(0) { $0 + $1.bytes } }
    public var removable: [RuleCandidate] { candidates.filter { $0.decision == .remove } }
}

public struct RuleEngine {
    let engine: Engine

    init(engine: Engine) { self.engine = engine }

    /// 内置 + 自定义规则，已应用用户覆盖。
    public func effectiveRules() -> [CleanupRule] {
        let config = engine.config
        let custom = config.customRules.map { rule -> CleanupRule in
            var copy = rule
            copy.isCustom = true
            return copy
        }
        return (BuiltinRules.all + custom).map { $0.applying(config.ruleOverrides[$0.id]) }
    }

    public func rule(id: String) -> CleanupRule? {
        effectiveRules().first { $0.id == id }
    }

    /// 覆盖某个路径的规则：规则目标与路径相同、是它的祖先，或在它下面。
    public func rulesCovering(path rawPath: String) -> [CleanupRule] {
        rulesCovering(path: rawPath, in: ruleTargets())
    }

    /// 已启用规则及其展开后的目标路径。展开通配要读目录，批量查询时先算一次再传给 `rulesCovering(path:in:)`。
    public func ruleTargets() -> [(rule: CleanupRule, roots: [String])] {
        effectiveRules().filter(\.enabled).map { ($0, targetRoots(of: $0)) }
    }

    public func rulesCovering(path rawPath: String, in targets: [(rule: CleanupRule, roots: [String])]) -> [CleanupRule] {
        let path = PathUtil.normalize(rawPath)
        return targets.filter { _, roots in
            roots.contains { PathUtil.isSameOrAncestor($0, of: path) || PathUtil.isAncestor(path, of: $0) }
        }.map(\.rule)
    }

    /// 规则作用的路径（展开通配后的父目录或目标路径），用于把增长归因到规则。
    public func targetRoots(of rule: CleanupRule) -> [String] {
        switch rule.target {
        case .paths(let paths): rule.cleanupInstruction == nil ? paths.flatMap { PathUtil.expandGlob($0) } : paths.map(PathUtil.normalize)
        case .versioned(let target): target.parents.flatMap { PathUtil.expandGlob($0) }
        case .aged(let target): target.parents.flatMap { PathUtil.expandGlob($0) }
        case .command(let target): target.measurePaths.flatMap { PathUtil.expandGlob($0) }
        }
    }

    public func buildReferenceIndex(for rules: [CleanupRule]) -> ReferenceIndex {
        var files = Set<String>()
        for rule in rules {
            if case .versioned(let target) = rule.target, target.policy.keepReferenced {
                files.formUnion(target.referenceFiles)
            }
        }
        guard !files.isEmpty else { return ReferenceIndex() }
        return ReferenceIndex.build(repositories: knownRepositories(), files: files)
    }

    /// 本机已知的 git 工作区：扫描缓存中的 + 上次 git 盘点结果中的（含缓存外的 worktree）。
    public func knownRepositories() -> [String] {
        var result = Set<String>()
        if let flagged = try? engine.cache.flaggedNodes(.gitRoot) {
            result.formUnion(flagged.map(\.path))
        }
        if let inventory = GitInventoryService(engine: engine).cachedInventory() {
            for group in inventory.groups {
                for clone in group.clones {
                    for worktree in clone.worktrees where worktree.exists {
                        result.insert(worktree.path)
                    }
                }
            }
        }
        return Array(result)
    }

    public func evaluateAll(onlyEnabled: Bool = true, progress: ((String) -> Void)? = nil) -> [RuleEvaluation] {
        let rules = effectiveRules().filter { !onlyEnabled || $0.enabled }
        let references = buildReferenceIndex(for: rules)
        return rules.map { rule in
            progress?(rule.title)
            return evaluate(rule, references: references)
        }
    }

    public func evaluate(_ rule: CleanupRule, references: ReferenceIndex? = nil) -> RuleEvaluation {
        let protected = ProtectedPaths(config: engine.config)
        if !rule.isCustom, let raw = rule.profilePath, raw.hasPrefix("~/") {
            let path = PathUtil.normalize(raw)
            if FileStat.realPath(path).map(PathUtil.normalize) != path {
                return RuleEvaluation(rule: rule, candidates: [], note: "目录不存在或指向其他位置")
            }
        }
        var evaluation: RuleEvaluation
        switch rule.target {
        case .paths(let patterns):
            let paths = rule.cleanupInstruction == nil ? patterns.flatMap { PathUtil.expandGlob($0) }
                : patterns.map(PathUtil.normalize).filter { FileStat.exists($0) }
            let candidates = paths.map { path -> RuleCandidate in
                let size = sizeOf(path)
                return RuleCandidate(
                    path: path, name: PathUtil.lastComponent(path), bytes: size.bytes, lastUsed: size.newest,
                    family: nil, version: nil, decision: .remove, reasons: [rule.cleanupInstruction ?? "整目录清理"], referencedBy: [], sizeFromCache: size.fromCache
                )
            }
            evaluation = RuleEvaluation(rule: rule, candidates: candidates, note: paths.isEmpty ? "本机不存在相关路径" : nil)
        case .versioned(let target):
            let index = references ?? (target.policy.keepReferenced ? buildReferenceIndex(for: [rule]) : ReferenceIndex())
            evaluation = evaluateVersioned(rule, target: target, references: index)
        case .aged(let target):
            evaluation = evaluateAged(rule, target: target)
        case .command(let target):
            let measured = target.measurePaths.flatMap { PathUtil.expandGlob($0) }
            let available = Shell.which(target.executable) != nil
            let candidates = measured.map { path -> RuleCandidate in
                let size = sizeOf(path)
                return RuleCandidate(
                    path: path, name: PathUtil.lastComponent(path), bytes: size.bytes, lastUsed: size.newest,
                    family: nil, version: nil, decision: available ? .remove : .keep,
                    reasons: [available ? "执行 \(target.commandLine)，实际释放量以执行后测量为准" : "未找到 \(target.executable)"],
                    referencedBy: [], sizeFromCache: size.fromCache
                )
            }
            evaluation = RuleEvaluation(rule: rule, candidates: candidates, note: available ? "命令清理：显示的是相关目录当前大小，不等于可释放量" : "未安装 \(target.executable)")
        }
        evaluation.candidates = evaluation.candidates.map { candidate in
            guard candidate.decision == .remove, let hit = protected.protectingPath(for: candidate.path) else { return candidate }
            if rule.isCustom, rule.cleanupInstruction?.isEmpty == false,
               ProtectedPaths(config: AppConfig()).protectingPath(for: candidate.path) == nil,
               !engine.config.protectedPaths.contains(where: {
                   PathUtil.isSameOrAncestor(PathUtil.normalize($0).lowercased(), of: candidate.path.lowercased())
               }) { return candidate }
            var copy = candidate
            copy.decision = .keep
            copy.reasons = ["受保护路径：\(PathUtil.display(hit))"]
            return copy
        }
        return evaluation
    }

    private func evaluateVersioned(_ rule: CleanupRule, target: VersionedTarget, references: ReferenceIndex) -> RuleEvaluation {
        guard let regex = try? NSRegularExpression(pattern: target.pattern) else {
            return RuleEvaluation(rule: rule, candidates: [], note: "正则无效：\(target.pattern)")
        }
        let groupNames = Set(["family", "version"].filter { target.pattern.contains("?<\($0)>") })
        var items: [RuleCandidate] = []
        for parent in target.parents.flatMap({ PathUtil.expandGlob($0) }) {
            for name in listNames(parent) {
                let range = NSRange(name.startIndex..., in: name)
                guard let match = regex.firstMatch(in: name, range: range) else { continue }
                func group(_ key: String) -> String? {
                    guard groupNames.contains(key) else { return nil }
                    let r = match.range(withName: key)
                    guard r.location != NSNotFound, let swiftRange = Range(r, in: name) else { return nil }
                    return String(name[swiftRange])
                }
                let path = PathUtil.join(parent, name)
                let size = sizeOf(path)
                let familyKey = PathUtil.display(parent) + "|" + (group("family") ?? "")
                items.append(RuleCandidate(
                    path: path, name: name, bytes: size.bytes, lastUsed: size.newest,
                    family: familyKey, version: group("version") ?? name,
                    decision: .remove, reasons: [], referencedBy: [], sizeFromCache: size.fromCache
                ))
            }
        }

        let policy = target.policy
        let now = Int64(Date().timeIntervalSince1970)
        let referenceUnknown = policy.keepReferenced && references.repositoryCount == 0
        let activity = policy.keepReferenced ? repositoryActivity() : [:]
        var result: [RuleCandidate] = []
        for (_, members) in Dictionary(grouping: items, by: { $0.family ?? "" }) {
            let sorted = members.sorted { VersionOrder.isNewer($0.version ?? $0.name, than: $1.version ?? $1.name) }
            for (rank, var item) in sorted.enumerated() {
                var keep: [String] = []
                if let n = policy.keepLatest, rank < n {
                    keep.append(n == 1 ? "最新版本" : "最新的 \(n) 个版本之一（第 \(rank + 1) 新）")
                }
                if let days = policy.keepWithinDays, item.lastUsed >= now - Int64(days) * 86_400 {
                    keep.append("\(days) 天内用过（\(Format.relative(epoch: item.lastUsed))）")
                }
                if policy.keepReferenced {
                    let token = target.referenceToken == .name ? item.name : (item.version ?? item.name)
                    let repos = references.repositories(referencing: token)
                    item.referencedBy = repos
                    if !repos.isEmpty {
                        let names = repos.prefix(3).map { PathUtil.display($0) }.joined(separator: "、")
                        var reason = "被 \(repos.count) 个仓库引用：\(names)\(repos.count > 3 ? " 等" : "")"
                        // 只因引用而保留、且引用方都很久没动时提示：处理掉这些仓库/worktree 后这个版本就能清。
                        let latest = repos.compactMap { activity[$0] }.max() ?? 0
                        if keep.isEmpty, latest > 0, now - latest > 21 * 86_400 {
                            reason += "（这些仓库最近一次改动在 \(Format.relative(epoch: latest))）"
                        }
                        keep.append(reason)
                    } else if referenceUnknown {
                        keep.append("还没有扫描到任何 git 仓库，无法判断是否被引用，暂时保留")
                    }
                }
                if keep.isEmpty {
                    item.decision = .remove
                    item.reasons = ["第 \(rank + 1) 新，最后使用 \(Format.relative(epoch: item.lastUsed))，未被引用"]
                } else {
                    item.decision = .keep
                    item.reasons = keep
                }
                result.append(item)
            }
        }
        result.sort {
            if $0.family != $1.family { return ($0.family ?? "") < ($1.family ?? "") }
            return VersionOrder.isNewer($0.version ?? $0.name, than: $1.version ?? $1.name)
        }
        return RuleEvaluation(rule: rule, candidates: result, note: items.isEmpty ? "本机没有匹配的版本目录" : nil)
    }

    /// AI 工具目录可能混有任务工作区和会话。仅接受直接子级、未打开的单链接缓存文件。
    /// 查询失败也保留。只读元数据，不打开文件或递归进入任务目录。
    static func idleCacheFile(_ path: String, cutoff: Int64) -> Bool {
        let name = PathUtil.lastComponent(path).lowercased()
        let reserved = ["auth", "token", "credential", "secret", "config", "setting", "history",
                        "session", "conversation", "memory", "memories", "task", "lock", "active"]
        guard !name.hasPrefix("."), !reserved.contains(where: name.contains),
              FileStat.realPath(path).map(PathUtil.normalize) == path else { return false }
        var info = stat()
        guard Darwin.lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_mtimespec.tv_sec > 0, info.st_mtimespec.tv_sec <= cutoff,
              !FileStat.exists(path + ".lock") else { return false }
        var pid: pid_t = 0
        return proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, 0, &pid, Int32(MemoryLayout<pid_t>.stride)) == 0
    }

    private func evaluateAged(_ rule: CleanupRule, target: AgedTarget) -> RuleEvaluation {
        let cutoff = Int64(Date().timeIntervalSince1970) - Int64(target.olderThanDays) * 86_400
        var result: [RuleCandidate] = []
        let cacheOnly = rule.isAICache
        for parent in target.parents.flatMap({ PathUtil.expandGlob($0) }) {
            if cacheOnly && FileStat.realPath(parent).map(PathUtil.normalize) != parent { continue }
            for name in listNames(parent) {
                if let pattern = target.namePattern, fnmatch(pattern, name, 0) != 0 { continue }
                let path = PathUtil.join(parent, name)
                if cacheOnly && !Self.idleCacheFile(path, cutoff: cutoff) { continue }
                let size = sizeOf(path)
                let stale = size.newest <= cutoff || target.olderThanDays == 0
                result.append(RuleCandidate(
                    path: path, name: name, bytes: size.bytes, lastUsed: size.newest, family: nil, version: nil,
                    decision: stale ? .remove : .keep,
                    reasons: [stale
                        ? (target.olderThanDays == 0 ? "全部清理" : "超过 \(target.olderThanDays) 天未更新（\(Format.relative(epoch: size.newest))）")
                        : "\(target.olderThanDays) 天内有更新（\(Format.relative(epoch: size.newest))）"],
                    referencedBy: [], sizeFromCache: size.fromCache
                ))
            }
        }
        result.sort { $0.bytes > $1.bytes }
        return RuleEvaluation(rule: rule, candidates: result, note: result.isEmpty ? "本机不存在相关路径" : nil)
    }

    private func listNames(_ directory: String) -> [String] {
        var names: [String] = []
        DirectoryReader().read(directory) { entry in
            if entry.name != ".DS_Store", !entry.name.hasPrefix("._") { names.append(entry.name) }
        }
        return names.sorted()
    }

    /// 仓库路径 → 最近活动时间：优先用 git 盘点结果，否则用扫描缓存里的最新修改时间。
    private func repositoryActivity() -> [String: Int64] {
        var result: [String: Int64] = [:]
        for entry in (try? engine.cache.flaggedNodes(.gitRoot)) ?? [] {
            result[entry.path] = entry.node.newest
        }
        for clone in GitInventoryService(engine: engine).cachedInventory()?.allClones ?? [] {
            for worktree in clone.worktrees where worktree.lastActivity > 0 {
                result[worktree.path] = worktree.lastActivity
            }
        }
        return result
    }

    func sizeOf(_ path: String) -> (bytes: Int64, newest: Int64, fromCache: Bool) {
        engine.sizeOf(path)
    }

    /// 把规则评估结果收拢成“按文件夹”的清理项。命令类规则不在这里，另外单独列。
    /// - `paths`：每个候选本身就是一个文件夹，只能整个删。
    /// - `aged` / `versioned`：同一父目录下的候选合成一个文件夹；仅 `aged` 允许整个删，
    ///   版本类目录里还有在用的版本，整个删会把它们一起删掉。
    public func folders(from evaluations: [RuleEvaluation]) -> [CleanupFolder] {
        let protected = ProtectedPaths(config: engine.config)
        var result: [CleanupFolder] = []
        for evaluation in evaluations where evaluation.rule.enabled {
            let rule = evaluation.rule
            switch rule.target {
            case .command:
                continue
            case .paths:
                for candidate in evaluation.removable {
                    result.append(CleanupFolder(
                        path: candidate.path, ruleID: rule.id, ruleTitle: rule.title, risk: rule.risk,
                        wholeBytes: candidate.bytes, allowWhole: true, note: rule.recovery
                    ))
                }
            case .aged, .versioned:
                let groups = Dictionary(grouping: evaluation.removable, by: { PathUtil.parent($0.path) })
                for (parent, candidates) in groups {
                    var allowWhole = false
                    if case .aged = rule.target, !rule.isAICache, rule.id != "homebrew.downloads" {
                        allowWhole = protected.protectingPath(for: parent) == nil
                    }
                    result.append(CleanupFolder(
                        path: parent, ruleID: rule.id, ruleTitle: rule.title, risk: rule.risk,
                        wholeBytes: sizeOf(parent).bytes,
                        partialPaths: candidates.map(\.path).sorted(),
                        partialBytes: candidates.reduce(0) { $0 + $1.bytes },
                        allowWhole: allowWhole, note: rule.recovery
                    ))
                }
            }
        }
        return result.sorted { lhs, rhs in
            if lhs.wholeBytes != rhs.wholeBytes { return lhs.wholeBytes > rhs.wholeBytes }
            return lhs.path < rhs.path
        }
    }

    /// 预览期间规则可能被关闭，或原本闲置的工具缓存已被使用。执行前再次检查。
    public func isCurrent(_ plan: CleanupPlan) -> Bool {
        let rules = effectiveRules().filter(\.enabled)
        return plan.items.allSatisfy { item in
            guard let rule = rules.first(where: { $0.id == item.ruleID }) else { return false }
            if !rule.isCustom, let raw = rule.profilePath {
                let path = PathUtil.normalize(raw)
                guard FileStat.realPath(path).map(PathUtil.normalize) == path else { return false }
            }
            if rule.isCustom, rule.cleanupInstruction?.isEmpty == false {
                guard item.aiFingerprint != nil, case .paths(let roots) = rule.target,
                      case .removeChildren(let parent, let children) = item.action,
                      roots.map(PathUtil.normalize).contains(parent), !children.isEmpty,
                      item.deletionMode == (rule.cleanupMode ?? engine.config.deletionMode),
                      !item.alwaysDelete, FileStat.lstat(parent)?.isSymlink == false else { return false }
                return children.allSatisfy { path in
                    PathUtil.normalize(path) == path && PathUtil.parent(path) == parent
                    && FileStat.lstat(path)?.isSymlink == false
                }
            }
            guard rule.isAICache else { return true }
            guard case .aged(let target) = rule.target, let pattern = target.namePattern,
                  case .removeChildren(let parent, let children) = item.action,
                  target.parents.map(PathUtil.normalize).contains(parent), !children.isEmpty else { return false }
            let cutoff = Int64(Date().timeIntervalSince1970) - Int64(target.olderThanDays) * 86_400
            return children.allSatisfy { path in
                PathUtil.parent(path) == parent && fnmatch(pattern, PathUtil.lastComponent(path), 0) == 0
                    && Self.idleCacheFile(path, cutoff: cutoff)
            }
        }
    }

    /// 按文件夹生成计划：每个文件夹一项。整个删走 removePath，只清旧的走 removeChildren。
    public func plan(folders: [(CleanupFolder, whole: Bool)], title: String) -> CleanupPlan {
        let items = folders.map { folder, whole -> PlanItem in
            let useWhole = (whole || folder.partialPaths.isEmpty) && folder.allowWhole
            let action: PlanAction
            let bytes: Int64
            if useWhole {
                action = .removePath(folder.path)
                bytes = folder.wholeBytes
            } else {
                action = .removeChildren(parent: folder.path, children: folder.partialPaths)
                bytes = folder.partialBytes
            }
            let basis = folder.note.map { "\(folder.ruleTitle)：\($0)" } ?? folder.ruleTitle
            let reason = basis + (useWhole ? "；整个文件夹" : "；只清旧的")
            return PlanItem(
                id: "folder:" + folder.id + (useWhole ? ":whole" : ":partial"),
                title: "\(folder.ruleTitle)：\(PathUtil.lastComponent(folder.path))",
                ruleID: folder.ruleID, action: action, estimatedBytes: bytes, risk: folder.risk,
                reason: reason, alwaysDelete: false
            )
        }
        return CleanupPlan(title: title, items: items)
    }

    /// 按勾选状态生成计划：路径类规则只取勾选的候选路径，命令类规则按规则 id 勾选。
    /// 两类分开处理：命令规则的测量路径可能和其他规则的候选重合，不能用同一个路径集合过滤。
    public func plan(from evaluations: [RuleEvaluation], checkedPaths: Set<String>, checkedCommandRules: Set<String>) -> CleanupPlan {
        func isCommand(_ evaluation: RuleEvaluation) -> Bool {
            if case .command = evaluation.rule.target { return true }
            return false
        }
        let paths = plan(from: evaluations.filter { !isCommand($0) }, only: checkedPaths)
        let commands = plan(from: evaluations.filter { isCommand($0) && checkedCommandRules.contains($0.rule.id) })
        return CleanupPlan(title: "规则清理", items: paths.items + commands.items)
    }

    /// 把评估结果中“清理”的候选转换成清理计划。
    public func plan(from evaluations: [RuleEvaluation], only paths: Set<String>? = nil) -> CleanupPlan {
        var items: [PlanItem] = []
        for evaluation in evaluations where evaluation.rule.enabled {
            let rule = evaluation.rule
            if case .command(let command) = rule.target {
                guard evaluation.candidates.contains(where: { $0.decision == .remove }) else { continue }
                if let paths, !evaluation.candidates.contains(where: { paths.contains($0.path) }) { continue }
                items.append(PlanItem(
                    id: "command:" + rule.id, title: rule.title, ruleID: rule.id, action: .command(command),
                    estimatedBytes: 0, risk: rule.risk, reason: "执行 \(command.commandLine)", alwaysDelete: false
                ))
                continue
            }
            for candidate in evaluation.removable {
                if let paths, !paths.contains(candidate.path) { continue }
                items.append(PlanItem(
                    id: "path:" + candidate.path, title: "\(rule.title)：\(candidate.name)", ruleID: rule.id,
                    action: .removePath(candidate.path), estimatedBytes: candidate.bytes, risk: rule.risk,
                    reason: candidate.reasons.joined(separator: "；"), alwaysDelete: rule.alwaysDelete
                ))
            }
        }
        return CleanupPlan(title: "规则清理", items: items)
    }
}
