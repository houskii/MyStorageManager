import Foundation

public enum RuleCategory: String, Codable, Sendable, CaseIterable {
    case cache, buildOutput, toolchain, logs, packageStore, simulator, appData, trash, custom

    public var title: String {
        switch self {
        case .cache: "缓存"
        case .buildOutput: "构建产物"
        case .toolchain: "工具链版本"
        case .logs: "日志"
        case .packageStore: "包缓存"
        case .simulator: "模拟器"
        case .appData: "应用数据"
        case .trash: "废纸篓"
        case .custom: "自定义"
        }
    }
}

public enum RuleRisk: String, Codable, Sendable, CaseIterable, Comparable {
    /// 可自动重建，删除只损失时间。
    case safe
    /// 重建代价较高（重新下载/编译）或可能影响工作状态，需要确认。
    case review
    /// 可能丢数据，只建议查看。
    case risky

    public var title: String {
        switch self {
        case .safe: "安全"
        case .review: "需确认"
        case .risky: "高风险"
        }
    }

    private var order: Int { self == .safe ? 0 : (self == .review ? 1 : 2) }
    public static func < (lhs: RuleRisk, rhs: RuleRisk) -> Bool { lhs.order < rhs.order }
}

/// 版本保留策略：任一条件满足即保留，三者都不满足才进入清理候选。
public struct VersionPolicy: Codable, Hashable, Sendable {
    /// 每个系列按版本号保留最新的 N 个。
    public var keepLatest: Int?
    /// 最近 D 天内有改动（被使用）的保留。
    public var keepWithinDays: Int?
    /// 被本机任一 git 仓库的配置文件引用的保留。
    public var keepReferenced: Bool

    public init(keepLatest: Int? = nil, keepWithinDays: Int? = nil, keepReferenced: Bool = false) {
        self.keepLatest = keepLatest
        self.keepWithinDays = keepWithinDays
        self.keepReferenced = keepReferenced
    }

    public var summary: String {
        var parts: [String] = []
        if let keepLatest { parts.append("保留最新 \(keepLatest) 个") }
        if let keepWithinDays { parts.append("保留 \(keepWithinDays) 天内用过的") }
        if keepReferenced { parts.append("保留被仓库引用的") }
        return parts.isEmpty ? "不保留" : parts.joined(separator: " · ")
    }
}

public enum ReferenceToken: String, Codable, Sendable {
    /// 用正则里的 version 分组去匹配。
    case version
    /// 用完整目录名去匹配。
    case name
}

public struct VersionedTarget: Codable, Hashable, Sendable {
    /// 版本目录的父目录，支持单层 * 通配。
    public var parents: [String]
    /// 匹配子项名称的正则，可含命名分组 family / version。
    public var pattern: String
    public var policy: VersionPolicy
    /// 在仓库根目录下查找版本引用的文件（相对路径）。
    public var referenceFiles: [String]
    public var referenceToken: ReferenceToken

    public init(parents: [String], pattern: String, policy: VersionPolicy, referenceFiles: [String] = [], referenceToken: ReferenceToken = .version) {
        self.parents = parents
        self.pattern = pattern
        self.policy = policy
        self.referenceFiles = referenceFiles
        self.referenceToken = referenceToken
    }
}

public struct AgedTarget: Codable, Hashable, Sendable {
    public var parents: [String]
    /// fnmatch 风格的名称过滤，nil 表示全部子项。
    public var namePattern: String?
    public var olderThanDays: Int

    public init(parents: [String], namePattern: String? = nil, olderThanDays: Int) {
        self.parents = parents
        self.namePattern = namePattern
        self.olderThanDays = olderThanDays
    }
}

public struct CommandTarget: Codable, Hashable, Sendable {
    public var executable: String
    public var arguments: [String]
    /// 执行前后测量这些路径，算出实际释放量。
    public var measurePaths: [String]

    public init(executable: String, arguments: [String], measurePaths: [String]) {
        self.executable = executable
        self.arguments = arguments
        self.measurePaths = measurePaths
    }

    public var commandLine: String { ([executable] + arguments).joined(separator: " ") }
}

public enum RuleTarget: Hashable, Sendable {
    /// 整个路径清理（支持单层 * 通配）。
    case paths([String])
    /// 按版本保留。
    case versioned(VersionedTarget)
    /// 按最后使用时间过期。
    case aged(AgedTarget)
    /// 调用工具自带的清理命令。
    case command(CommandTarget)

    public var kindTitle: String {
        switch self {
        case .paths: "整目录"
        case .versioned: "版本保留"
        case .aged: "按时间过期"
        case .command: "官方命令"
        }
    }
}

extension RuleTarget: Codable {
    private enum CodingKeys: String, CodingKey { case kind, paths, versioned, aged, command }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "paths": self = .paths(try container.decode([String].self, forKey: .paths))
        case "versioned": self = .versioned(try container.decode(VersionedTarget.self, forKey: .versioned))
        case "aged": self = .aged(try container.decode(AgedTarget.self, forKey: .aged))
        case "command": self = .command(try container.decode(CommandTarget.self, forKey: .command))
        case let other: throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "未知规则类型 \(other)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .paths(let paths):
            try container.encode("paths", forKey: .kind)
            try container.encode(paths, forKey: .paths)
        case .versioned(let target):
            try container.encode("versioned", forKey: .kind)
            try container.encode(target, forKey: .versioned)
        case .aged(let target):
            try container.encode("aged", forKey: .kind)
            try container.encode(target, forKey: .aged)
        case .command(let target):
            try container.encode("command", forKey: .kind)
            try container.encode(target, forKey: .command)
        }
    }
}

public struct CleanupRule: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    public var ecosystem: String
    public var category: RuleCategory
    public var risk: RuleRisk
    /// 这是什么。
    public var summary: String
    /// 删掉的代价 / 怎么恢复：这就是时间与空间的交换。
    public var recovery: String
    public var target: RuleTarget
    public var enabled: Bool
    /// 不论全局设置，始终直接删除（如清空废纸篓）。
    public var alwaysDelete: Bool
    /// 用户自定义规则。
    public var isCustom: Bool
    /// 只允许在已勾选的候选中进一步筛选，标题仍用作标签。
    public var cleanupInstruction: String? = nil
    /// 未设置时跟随全局清理方式。alwaysDelete 优先。
    public var cleanupMode: DeletionMode? = nil

    public init(
        id: String, title: String, ecosystem: String, category: RuleCategory, risk: RuleRisk,
        summary: String, recovery: String, target: RuleTarget, enabled: Bool = true, alwaysDelete: Bool = false, isCustom: Bool = false
    ) {
        self.id = id
        self.title = title
        self.ecosystem = ecosystem
        self.category = category
        self.risk = risk
        self.summary = summary
        self.recovery = recovery
        self.target = target
        self.enabled = enabled
        self.alwaysDelete = alwaysDelete
        self.isCustom = isCustom
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        ecosystem = try container.decodeIfPresent(String.self, forKey: .ecosystem) ?? "自定义"
        category = try container.decodeIfPresent(RuleCategory.self, forKey: .category) ?? .custom
        risk = try container.decodeIfPresent(RuleRisk.self, forKey: .risk) ?? .review
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        recovery = try container.decodeIfPresent(String.self, forKey: .recovery) ?? ""
        target = try container.decode(RuleTarget.self, forKey: .target)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        alwaysDelete = try container.decodeIfPresent(Bool.self, forKey: .alwaysDelete) ?? false
        isCustom = try container.decodeIfPresent(Bool.self, forKey: .isCustom) ?? true
        cleanupInstruction = try container.decodeIfPresent(String.self, forKey: .cleanupInstruction)
        cleanupMode = try container.decodeIfPresent(DeletionMode.self, forKey: .cleanupMode)
    }

    /// 应用用户覆盖后的规则。
    public func applying(_ override: RuleOverride?) -> CleanupRule {
        guard let override else { return self }
        var rule = self
        if let enabled = override.enabled { rule.enabled = enabled }
        switch rule.target {
        case .versioned(var target):
            if let keepLatest = override.keepLatest { target.policy.keepLatest = keepLatest > 0 ? keepLatest : nil }
            if let days = override.keepWithinDays { target.policy.keepWithinDays = days > 0 ? days : nil }
            if let referenced = override.keepReferenced { target.policy.keepReferenced = referenced }
            rule.target = .versioned(target)
        case .aged(var target):
            if let days = override.olderThanDays, days > 0 { target.olderThanDays = days }
            rule.target = .aged(target)
        default:
            break
        }
        return rule
    }
}
