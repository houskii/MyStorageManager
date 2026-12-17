import Foundation

/// 清理的维度是文件夹：同一规则在一个目录下的候选合并成一项，避免逐文件执行。
public struct CleanupFolder: Identifiable, Hashable, Sendable {
    /// 文件夹（规则候选的上一级目录，或整目录规则的候选本身）。
    public var path: String
    public var ruleID: String
    public var ruleTitle: String
    public var risk: RuleRisk
    /// 整个文件夹的大小，取扫描缓存。
    public var wholeBytes: Int64
    /// 规则判为清理的、在这个文件夹里的候选。
    public var partialPaths: [String]
    public var partialBytes: Int64
    /// 是否允许整个文件夹删除。只有按时间过期的规则、且文件夹不在保护名单里才允许。
    public var allowWhole: Bool
    /// 规则的 recovery 一句话。
    public var note: String?

    public var id: String { ruleID + "|" + path }

    public init(
        path: String, ruleID: String, ruleTitle: String, risk: RuleRisk, wholeBytes: Int64,
        partialPaths: [String] = [], partialBytes: Int64 = 0, allowWhole: Bool, note: String? = nil
    ) {
        self.path = path
        self.ruleID = ruleID
        self.ruleTitle = ruleTitle
        self.risk = risk
        self.wholeBytes = wholeBytes
        self.partialPaths = partialPaths
        self.partialBytes = partialBytes
        self.allowWhole = allowWhole
        self.note = note
    }
}
