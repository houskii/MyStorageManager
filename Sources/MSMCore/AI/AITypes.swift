import Foundation

/// AI 对“这个路径能不能删”的结论。
public enum AIVerdict: String, Codable, CaseIterable, Sendable {
    case forbid, keep, review, delete

    public var title: String {
        switch self {
        case .forbid: "禁止删除"
        case .keep: "建议保留"
        case .review: "需要分析"
        case .delete: "建议删除"
        }
    }

    /// 解析时同时接受英文 rawValue 和中文标题，忽略大小写与空格差异。
    public init?(loose raw: String) {
        let normalized = raw.filter { !$0.isWhitespace }.lowercased()
        for verdict in AIVerdict.allCases where verdict.rawValue.lowercased() == normalized || verdict.title.lowercased() == normalized {
            self = verdict
            return
        }
        return nil
    }
}

public struct AIReply: Codable, Hashable, Sendable {
    public var verdict: AIVerdict
    public var summary: String
    public var category: String
    public var source: String
    public var impact: String
    public var reasons: [String]

    public init(verdict: AIVerdict, summary: String = "", category: String = "", source: String = "", impact: String = "", reasons: [String] = []) {
        self.verdict = verdict
        self.summary = summary
        self.category = category
        self.source = source
        self.impact = impact
        self.reasons = reasons
    }

    /// 模型可能省略字段：缺失的字符串给空串、reasons 给空数组。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(String.self, forKey: .verdict)
        guard let verdict = AIVerdict(loose: raw) else {
            throw DecodingError.dataCorruptedError(forKey: .verdict, in: container, debugDescription: "无法识别的结论：\(raw)")
        }
        self.verdict = verdict
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        category = try container.decodeIfPresent(String.self, forKey: .category) ?? ""
        source = try container.decodeIfPresent(String.self, forKey: .source) ?? ""
        impact = try container.decodeIfPresent(String.self, forKey: .impact) ?? ""
        reasons = try container.decodeIfPresent([String].self, forKey: .reasons) ?? []
    }
}

/// 发给模型的上下文。字段都用绝对路径，时间已经转成 ISO8601 字符串。
public struct AIContext: Codable, Hashable, Sendable {
    public struct GrowthPoint: Codable, Hashable, Sendable {
        public var at: String
        public var bytes: Int64
    }

    public struct Growth: Codable, Hashable, Sendable {
        /// 最近的快照，最多 12 个，按时间正序。
        public var points: [GrowthPoint]
        public var previousSnapshotAt: String?
        public var previousBytes: Int64?
        public var deltaSincePrevious: Int64?
        public var firstSeenAt: String?
    }

    public struct Child: Codable, Hashable, Sendable {
        public var path: String
        public var isDirectory: Bool
        public var bytes: Int64
        public var share: Double
        public var modifiedAt: String?
        public var previousBytes: Int64?
        public var delta: Int64?
        /// 只有第一层子项有下一层。
        public var children: [Child]?
    }

    public struct Rule: Codable, Hashable, Sendable {
        public var id: String
        public var title: String
        public var ecosystem: String
        /// 风险等级的中文标题（安全 / 需确认 / 高风险）。
        public var risk: String
        public var summary: String
        public var recovery: String
    }

    public struct GitRef: Codable, Hashable, Sendable {
        public var path: String
        public var remoteURL: String?
        public var branch: String?
        public var state: String
        public var unpushedCommits: Int?
        public var lastActivity: String?
        /// inside：路径在这个工作区里；contains：这个工作区在路径下面。
        public var relation: String
    }

    public struct CleanupRecord: Codable, Hashable, Sendable {
        public var date: String
        public var path: String
        public var removedBytes: Int64
        public var source: String
        public var relation: String
    }

    public var path: String
    public var isDirectory: Bool
    public var bytes: Int64
    public var files: Int64
    public var directories: Int64
    /// 子树最新修改时间。
    public var modifiedAt: String?
    /// 路径本身的创建时间。
    public var createdAt: String?
    public var growth: Growth
    public var children: [Child]
    public var rules: [Rule]
    public var git: [GitRef]
    public var cleanupHistory: [CleanupRecord]
    public var protectedReason: String?

    public init(
        path: String, isDirectory: Bool, bytes: Int64, files: Int64, directories: Int64,
        modifiedAt: String?, createdAt: String?, growth: Growth,
        children: [Child], rules: [Rule], git: [GitRef], cleanupHistory: [CleanupRecord], protectedReason: String?
    ) {
        self.path = path
        self.isDirectory = isDirectory
        self.bytes = bytes
        self.files = files
        self.directories = directories
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
        self.growth = growth
        self.children = children
        self.rules = rules
        self.git = git
        self.cleanupHistory = cleanupHistory
        self.protectedReason = protectedReason
    }
}

public struct AIAnalysisResult: Codable, Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    public var reply: AIReply
    /// AIConfig.backendTitle。
    public var backend: String
    public var analyzedAt: Date
    public var bytesAtAnalysis: Int64
    public var durationSeconds: Double

    public init(path: String, reply: AIReply, backend: String, analyzedAt: Date, bytesAtAnalysis: Int64, durationSeconds: Double) {
        self.path = path
        self.reply = reply
        self.backend = backend
        self.analyzedAt = analyzedAt
        self.bytesAtAnalysis = bytesAtAnalysis
        self.durationSeconds = durationSeconds
    }
}

/// ISO8601 字符串转换。ISO8601DateFormatter 不保证线程安全，这里统一加锁。
enum AITime {
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let lock = NSLock()

    static func string(_ epoch: Int64) -> String? {
        guard epoch > 0 else { return nil }
        return string(Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    static func string(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}
