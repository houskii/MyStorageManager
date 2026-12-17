import Foundation

public enum GitEntryState: String, Codable, Sendable {
    /// 工作区或暂存区有修改。
    case modified
    /// 整个子项都没有被 git 跟踪。
    case untracked
    /// 命中 .gitignore。
    case ignored
    /// .git：仓库数据。
    case repoData
}

/// 磁盘页名字后面 git 标签用的子项状态。已跟踪且无修改的子项不返回。
public struct GitEntryStatus: Hashable, Sendable {
    public var state: GitEntryState
    /// 有修改时是改动条数；其他状态为 0。
    public var count: Int

    public init(state: GitEntryState, count: Int = 0) {
        self.state = state
        self.count = count
    }
}
