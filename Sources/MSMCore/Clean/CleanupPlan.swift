import Foundation

public enum PlanAction: Codable, Hashable, Sendable {
    case removePath(String)
    /// 只清文件夹里规则判为清理的子项，文件夹本身保留。
    case removeChildren(parent: String, children: [String])
    case command(CommandTarget)
    case git(GitOperation)

    public var kind: String {
        switch self {
        case .removePath: "path"
        case .removeChildren: "path-group"
        case .command: "command"
        case .git(let operation): "git." + operation.kind
        }
    }

    public var primaryPath: String {
        switch self {
        case .removePath(let path): path
        case .removeChildren(let parent, _): parent
        case .command(let command): command.commandLine
        case .git(let operation): operation.path
        }
    }
}

public struct PlanItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var ruleID: String?
    public var action: PlanAction
    public var estimatedBytes: Int64
    public var risk: RuleRisk
    public var reason: String
    /// 不论删除方式设置，始终直接删除（例如清空废纸篓）。
    public var alwaysDelete: Bool
    /// 已核准的单项处理方式。未设置时沿用本次计划的选择。
    public var deletionMode: DeletionMode? = nil
    public var aiFingerprint: [String: String]? = nil

    public func mode(fallback: DeletionMode) -> DeletionMode {
        alwaysDelete ? .delete : (deletionMode ?? fallback)
    }

    public init(id: String, title: String, ruleID: String?, action: PlanAction, estimatedBytes: Int64, risk: RuleRisk, reason: String, alwaysDelete: Bool, deletionMode: DeletionMode? = nil) {
        self.id = id
        self.title = title
        self.ruleID = ruleID
        self.action = action
        self.estimatedBytes = estimatedBytes
        self.risk = risk
        self.reason = reason
        self.alwaysDelete = alwaysDelete
        self.deletionMode = deletionMode
    }
}

public struct CleanupPlan: Codable, Sendable {
    public var title: String
    public var items: [PlanItem]

    public init(title: String, items: [PlanItem]) {
        self.title = title
        self.items = items
    }

    public var estimatedBytes: Int64 { items.reduce(0) { $0 + $1.estimatedBytes } }

    /// 合并多个计划：同 id 去重；路径清理只保留祖先那条，命令和 git 条目原样保留。
    public static func merged(_ plans: [CleanupPlan], title: String) -> CleanupPlan {
        var seen = Set<String>()
        var items: [PlanItem] = []
        for plan in plans {
            for item in plan.items where seen.insert(item.id).inserted {
                items.append(item)
            }
        }
        let paths = items.compactMap { item -> String? in
            if case .removePath(let path) = item.action { return path }
            return nil
        }
        let pathSet = Set(paths)
        var firstIndexForPath: [String: Int] = [:]
        for (index, item) in items.enumerated() {
            if case .removePath(let path) = item.action, firstIndexForPath[path] == nil {
                firstIndexForPath[path] = index
            }
        }
        items = items.enumerated().filter { index, item in
            guard case .removePath(let path) = item.action else { return true }
            if pathSet.contains(where: { $0 != path && PathUtil.isAncestor($0, of: path) }) { return false }
            return firstIndexForPath[path] == index
        }.map { $0.element }
        return CleanupPlan(title: title, items: items)
    }
}

/// 清理保护名单：结构性目录保护自身及其上级，敏感目录与用户名单保护整棵子树及其上级。
/// 比较时不区分大小写（APFS 默认大小写不敏感，~/.SSH 与 ~/.ssh 是同一个目录）。
public struct ProtectedPaths: Sendable {
    /// 永久应用锁仅命中目录自身，不向子项传播，也不对这些目录写入文件系统标志。
    public static let permanent = ["/", PathUtil.home]
    public static func permanentLock(_ path: String) -> Bool {
        let key = PathUtil.normalize(path).lowercased()
        return permanent.contains { $0.lowercased() == key }
    }

    private let exact: [String: String]
    private let subtrees: [(key: String, path: String)]
    private let allowedOutsideHome = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]

    public init(config: AppConfig) {
        let exactPaths = Self.permanent + [
            "~/Library", "~/Library/Caches", "~/Library/Application Support", "~/Library/Developer",
            "~/Library/Containers", "~/Library/Group Containers", "~/Documents", "~/Desktop", "~/Downloads",
            "~/Pictures", "~/Movies", "~/Music", "~/code", "~/.gradle", "~/.konan", "~/.npm", "~/.cache",
            "~/Library/Android/sdk", "~/.Trash"
        ].map(PathUtil.normalize)
        exact = Dictionary(exactPaths.map { ($0.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        subtrees = ([
            "~/.ssh", "~/.gnupg", "~/Library/Keychains", "~/Library/Mobile Documents",
            "~/Library/Application Support/MyStorageManager", "~/Pictures/Photos Library.photoslibrary"
        ] + config.protectedPaths.flatMap { raw -> [String] in
            let path = PathUtil.normalize(raw)
            return [path, FileStat.realPath(path)].compactMap { $0 }
        }).map(PathUtil.normalize).map { ($0.lowercased(), $0) }
    }

    /// 命中时返回原因（保护项路径或说明）。
    public func protectingPath(for rawPath: String) -> String? {
        guard !rawPath.trimmingCharacters(in: .whitespaces).isEmpty else { return "空路径" }
        let path = PathUtil.normalize(rawPath)
        var candidates = [path]
        // 中间某层是符号链接时，按解析后的真实位置再查一次。
        let parent = PathUtil.parent(path)
        if let realParent = FileStat.realPath(parent).map(PathUtil.normalize), realParent != parent {
            candidates.append(PathUtil.join(realParent, PathUtil.lastComponent(path)))
        }
        for candidate in candidates {
            if let hit = check(candidate) { return hit }
        }
        return nil
    }

    private func check(_ path: String) -> String? {
        let key = path.lowercased()
        if let hit = exact[key] { return hit }
        if let hit = subtrees.first(where: { PathUtil.isSameOrAncestor($0.key, of: key) }) { return hit.path }
        if let hit = subtrees.first(where: { PathUtil.isAncestor(key, of: $0.key) }) { return "包含受保护的 \(hit.path)" }
        if let hit = exact.first(where: { PathUtil.isAncestor(key, of: $0.key) }) { return "包含受保护的 \(hit.value)" }
        if key.split(separator: "/").contains(".git") { return "git 仓库内部（.git）" }
        let home = PathUtil.home.lowercased()
        if !PathUtil.isAncestor(home, of: key), !allowedOutsideHome.contains(where: { PathUtil.isAncestor($0, of: key) }) {
            return "主目录之外"
        }
        return nil
    }
}

extension AppConfig {
    /// 返回包含此项、或被此项包含的用户保护路径。命令与仓库操作无法逐文件拆分。
    public func overlappingProtection(_ path: String) -> String? {
        guard !protectedPaths.isEmpty else { return nil }
        let normalized = PathUtil.normalize(path)
        let candidates = [normalized, FileStat.realPath(normalized)].compactMap { $0?.lowercased() }
        return protectedPaths.map(PathUtil.normalize).first { root in
            let keys = [root, FileStat.realPath(root)].compactMap { $0?.lowercased() }
            return candidates.contains { candidate in
                keys.contains { PathUtil.isSameOrAncestor($0, of: candidate) || PathUtil.isAncestor(candidate, of: $0) }
            }
        }
    }
}
