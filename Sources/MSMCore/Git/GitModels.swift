import Foundation

public enum WorktreeState: String, Codable, Sendable {
    /// 没有修改，也没有未跟踪文件。
    case clean
    /// 只有未跟踪文件（不含 .gitignore 忽略的），删除前需要备份。
    case untrackedOnly
    /// 有未提交的修改。
    case dirty
    /// 目录已经不存在（或其中的 .git 链接丢失），只剩 .git/worktrees 下的登记信息。
    case missing
    /// git status 失败或超时。
    case unknown

    public var title: String {
        switch self {
        case .clean: "干净"
        case .untrackedOnly: "有未跟踪文件"
        case .dirty: "有未提交修改"
        case .missing: "已失效"
        case .unknown: "状态未知"
        }
    }
}

public struct GitWorktree: Codable, Identifiable, Hashable, Sendable {
    enum CodingKeys: String, CodingKey {
        case path, isMain, exists, prunable, locked, branch, head, detached, bytes, sizeFromCache
        case lastActivity, lastCommit, state, modifiedCount, untrackedCount, unpushedOnHead, orphanCommits
        case adminName, adminBytes, statusError, operationInProgress, hasSubmodules
    }

    public var id: String { path }
    public var path: String
    public var isMain: Bool
    public var exists: Bool
    public var prunable: Bool
    public var locked: Bool
    public var branch: String?
    public var head: String?
    public var detached: Bool
    /// 工作区大小（不含 .git 和嵌套在里面的其他 worktree）。
    public var bytes: Int64
    public var sizeFromCache: Bool
    /// 工作区内容和 HEAD reflog 的最新修改时间。
    public var lastActivity: Int64
    public var lastCommit: Int64
    public var state: WorktreeState
    public var modifiedCount: Int
    public var untrackedCount: Int
    /// HEAD 上不在任何远端分支里的提交数。
    public var unpushedOnHead: Int?
    /// detached HEAD 上不属于任何分支的提交数（删 worktree 会丢）。
    public var orphanCommits: Int?
    /// .git/worktrees/<name> 登记目录（含该 worktree 的 index）。
    public var adminName: String?
    public var adminBytes: Int64
    public var statusError: String?
    /// 管理目录里发现的进行中操作（rebase/merge/cherry-pick 等）。
    public var operationInProgress: String?
    /// 工作区根目录有 .gitmodules。
    public var hasSubmodules: Bool

    /// 移除 worktree 是否安全；分支引用留在仓库里，提交不会丢。
    public var removalBlockers: [String] {
        guard !isMain else { return ["主工作区不能作为 worktree 移除，请使用删除/瘦身仓库"] }
        var blockers: [String] = []
        if locked { blockers.append("worktree 已被 git worktree lock 锁定") }
        if let operationInProgress { blockers.append("有进行中的 git 操作：\(operationInProgress)") }
        if hasSubmodules { blockers.append("工作区包含 submodule，移除会丢掉子模块里的本地内容") }
        switch state {
        case .dirty: blockers.append("有 \(modifiedCount) 处未提交修改")
        case .unknown: blockers.append("无法读取状态：\(statusError ?? "未知错误")")
        default: break
        }
        if let orphanCommits, orphanCommits > 0 { blockers.append("detached HEAD 上有 \(orphanCommits) 个不属于任何分支的提交") }
        if detached, orphanCommits == nil { blockers.append("detached HEAD 上是否有独有提交无法确认") }
        return blockers
    }
}

extension GitWorktree {
    /// 旧版 git-inventory.json 没有新增字段，缺失时按“没有进行中操作 / 没有 submodule”处理。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        isMain = try container.decode(Bool.self, forKey: .isMain)
        exists = try container.decode(Bool.self, forKey: .exists)
        prunable = try container.decode(Bool.self, forKey: .prunable)
        locked = try container.decode(Bool.self, forKey: .locked)
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        head = try container.decodeIfPresent(String.self, forKey: .head)
        detached = try container.decode(Bool.self, forKey: .detached)
        bytes = try container.decode(Int64.self, forKey: .bytes)
        sizeFromCache = try container.decode(Bool.self, forKey: .sizeFromCache)
        lastActivity = try container.decode(Int64.self, forKey: .lastActivity)
        lastCommit = try container.decode(Int64.self, forKey: .lastCommit)
        state = try container.decode(WorktreeState.self, forKey: .state)
        modifiedCount = try container.decode(Int.self, forKey: .modifiedCount)
        untrackedCount = try container.decode(Int.self, forKey: .untrackedCount)
        unpushedOnHead = try container.decodeIfPresent(Int.self, forKey: .unpushedOnHead)
        orphanCommits = try container.decodeIfPresent(Int.self, forKey: .orphanCommits)
        adminName = try container.decodeIfPresent(String.self, forKey: .adminName)
        adminBytes = try container.decode(Int64.self, forKey: .adminBytes)
        statusError = try container.decodeIfPresent(String.self, forKey: .statusError)
        operationInProgress = try container.decodeIfPresent(String.self, forKey: .operationInProgress)
        hasSubmodules = try container.decodeIfPresent(Bool.self, forKey: .hasSubmodules) ?? false
    }
}

public struct GitClone: Codable, Identifiable, Hashable, Sendable {
    public var id: String { commonDir }
    /// 共享的 .git 目录。
    public var commonDir: String
    public var mainWorktree: String?
    public var remoteName: String?
    public var remoteURL: String?
    public var remoteKey: String
    public var otherRemotes: [String: String]
    public var gitDirBytes: Int64
    public var packBytes: Int64
    public var looseBytes: Int64
    public var garbageBytes: Int64
    public var lfsBytes: Int64
    public var shallow: Bool
    public var partialFilter: String?
    public var localBranches: Int
    /// 所有本地分支上不在任何远端分支里的提交数；nil 表示超时未知。
    public var unpushedCommits: Int?
    public var unpushedBranches: [String: Int]
    public var stashCount: Int
    public var hasSubmodules: Bool
    public var worktrees: [GitWorktree]
    public var error: String?

    public var worktreeBytes: Int64 { worktrees.reduce(0) { $0 + $1.bytes } }
    public var totalBytes: Int64 { gitDirBytes + worktreeBytes }
    public var lastActivity: Int64 { worktrees.map(\.lastActivity).max() ?? 0 }
    public var linkedWorktrees: [GitWorktree] { worktrees.filter { !$0.isMain } }
    public var prunableWorktrees: [GitWorktree] { worktrees.filter { $0.prunable || !$0.exists } }
    public var main: GitWorktree? { worktrees.first { $0.isMain } }

    /// 删除整个 clone（工作区 + .git）前必须满足的条件。
    public var deletionBlockers: [String] {
        var blockers: [String] = []
        if remoteURL == nil { blockers.append("没有远端，删除后无法重新获取") }
        switch unpushedCommits {
        case .none: blockers.append("无法确认是否有未推送的提交")
        case .some(let count) where count > 0:
            let detail = unpushedBranches.sorted { $0.value > $1.value }.prefix(5).map { "\($0.key)(\($0.value))" }.joined(separator: "、")
            blockers.append(detail.isEmpty
                ? "有 \(count) 个本地提交不在任何远端分支上（不属于本地分支，挂在 notes 等其他引用上）"
                : "有 \(count) 个本地提交未推送：\(detail)")
        default: break
        }
        if stashCount > 0 { blockers.append("有 \(stashCount) 个 stash") }
        if hasSubmodules { blockers.append("包含 submodule，删除会丢掉子模块里的本地内容") }
        let liveLinked = linkedWorktrees.filter(\.exists)
        if !liveLinked.isEmpty { blockers.append("还有 \(liveLinked.count) 个 linked worktree 依赖这个 .git，请先移除它们") }
        if let main, main.state == .dirty { blockers.append("主工作区有 \(main.modifiedCount) 处未提交修改") }
        if let main, main.state == .unknown { blockers.append("主工作区状态未知") }
        if let main, let operation = main.operationInProgress { blockers.append("主工作区有进行中的 git 操作：\(operation)") }
        if let main, main.detached, (main.orphanCommits ?? 1) > 0 { blockers.append("主工作区 detached HEAD 上有不属于任何分支的提交") }
        let lockedLinked = linkedWorktrees.filter(\.locked)
        if !lockedLinked.isEmpty { blockers.append("有 \(lockedLinked.count) 个 linked worktree 被 lock，目录可能只是暂时不可见") }
        let missingOrphans = linkedWorktrees.filter { !$0.exists && $0.detached && ($0.orphanCommits ?? 1) > 0 }
        if !missingOrphans.isEmpty { blockers.append("有 \(missingOrphans.count) 个已失效的 linked worktree 在 detached HEAD 上有独有提交") }
        if mainWorktree == nil { blockers.append("bare 仓库暂不支持") }
        return blockers
    }

    /// 重新 clone 为 depth=1 前必须满足的条件。
    public var slimBlockers: [String] {
        var blockers = deletionBlockers
        if lfsBytes > 0 { blockers.append("使用了 Git LFS，暂不支持自动瘦身") }
        if let main, main.detached { blockers.append("主工作区处于 detached HEAD") }
        if shallow, gitDirBytes < 500_000_000 { blockers.append("已经是浅克隆，瘦身收益很小") }
        return blockers
    }
}

public struct GitRemoteGroup: Codable, Identifiable, Hashable, Sendable {
    public var id: String { key }
    /// 归一化后的远端地址（host/path），无远端时为 local:<路径>。
    public var key: String
    public var displayURL: String
    public var clones: [GitClone]

    public var totalBytes: Int64 { clones.reduce(0) { $0 + $1.totalBytes } }
    public var gitDirBytes: Int64 { clones.reduce(0) { $0 + $1.gitDirBytes } }
    public var worktreeCount: Int { clones.reduce(0) { $0 + $1.worktrees.count } }
    public var lastActivity: Int64 { clones.map(\.lastActivity).max() ?? 0 }
}

public struct GitInventory: Codable, Sendable {
    public var generatedAt: Date
    public var groups: [GitRemoteGroup]
    public var durationSeconds: Double

    public var totalBytes: Int64 { groups.reduce(0) { $0 + $1.totalBytes } }
    public var cloneCount: Int { groups.reduce(0) { $0 + $1.clones.count } }
    public var worktreeCount: Int { groups.reduce(0) { $0 + $1.worktreeCount } }
    public var allClones: [GitClone] { groups.flatMap(\.clones) }
}

public enum GitOperation: Codable, Hashable, Sendable {
    /// git worktree prune：清掉目录已不存在的 worktree 登记。
    case pruneWorktrees(commonDir: String)
    /// 移除一个 linked worktree（分支保留）。
    case removeWorktree(commonDir: String, worktree: String)
    /// 删除整个 clone（先备份未跟踪文件）。
    case deleteClone(commonDir: String, worktree: String)
    /// 备份未跟踪文件 → depth=1 重新 clone → 恢复文件 → 替换原目录。
    case slimClone(commonDir: String, worktree: String)

    public var kind: String {
        switch self {
        case .pruneWorktrees: "prune"
        case .removeWorktree: "remove-worktree"
        case .deleteClone: "delete-clone"
        case .slimClone: "slim-clone"
        }
    }

    public var path: String {
        switch self {
        case .pruneWorktrees(let commonDir): commonDir
        case .removeWorktree(_, let worktree), .deleteClone(_, let worktree), .slimClone(_, let worktree): worktree
        }
    }

    public var commonDir: String {
        switch self {
        case .pruneWorktrees(let commonDir), .removeWorktree(let commonDir, _), .deleteClone(let commonDir, _), .slimClone(let commonDir, _): commonDir
        }
    }

    public var title: String {
        switch self {
        case .pruneWorktrees: "清理失效的 worktree 登记"
        case .removeWorktree: "移除 worktree"
        case .deleteClone: "删除仓库（备份未跟踪文件）"
        case .slimClone: "瘦身仓库（depth=1 重新 clone）"
        }
    }
}

public enum GitURL {
    /// git@host:group/repo.git、ssh://git@host:22/group/repo、https://host/group/repo.git → host/group/repo
    public static func normalize(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var scpLike = false
        if let scheme = value.range(of: "://") {
            value = String(value[scheme.upperBound...])
        } else {
            scpLike = true
        }
        if let at = value.firstIndex(of: "@"), at < (value.firstIndex(of: "/") ?? value.endIndex) {
            value = String(value[value.index(after: at)...])
        }
        if let colon = value.firstIndex(of: ":"), !value[..<colon].contains("/") {
            let host = value[..<colon]
            var rest = value[value.index(after: colon)...]
            if !scpLike || rest.first?.isNumber == true, let slash = rest.firstIndex(of: "/"), rest[..<slash].allSatisfy(\.isNumber) {
                rest = rest[rest.index(after: slash)...]
            }
            value = host + "/" + rest
        }
        while value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix(".git") { value.removeLast(4) }
        if let slash = value.firstIndex(of: "/") {
            value = value[..<slash].lowercased() + value[slash...]
        } else {
            value = value.lowercased()
        }
        return value
    }
}
