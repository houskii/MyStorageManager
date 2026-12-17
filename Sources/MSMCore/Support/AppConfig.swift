import Foundation

public enum DeletionMode: String, Codable, Sendable, CaseIterable {
    /// 移入废纸篓：可恢复，但清空废纸篓前不释放空间。
    case trash
    /// 直接删除：立即释放空间，不可恢复。
    case delete

    public var title: String { self == .trash ? "移入废纸篓" : "直接删除" }
}

/// 用户对内置规则的参数覆盖，例如把 konan 的保留数量从 2 改成 3。
public struct RuleOverride: Codable, Hashable, Sendable {
    public var enabled: Bool?
    public var keepLatest: Int?
    public var keepWithinDays: Int?
    public var keepReferenced: Bool?
    public var olderThanDays: Int?

    public init(enabled: Bool? = nil, keepLatest: Int? = nil, keepWithinDays: Int? = nil, keepReferenced: Bool? = nil, olderThanDays: Int? = nil) {
        self.enabled = enabled
        self.keepLatest = keepLatest
        self.keepWithinDays = keepWithinDays
        self.keepReferenced = keepReferenced
        self.olderThanDays = olderThanDays
    }
}

/// AI 分析的配置。默认复用 App 进程里常驻的 dsh（ACP 协议），
/// 每次分析在同一个进程里新开一个会话；也可以退回一次性命令或 OpenAI 兼容接口。
public struct AIConfig: Codable, Hashable, Sendable {
    public enum Backend: String, Codable, CaseIterable, Sendable {
        case acp, command, openAI, codexRPC

        public var title: String {
            switch self {
            case .acp: "Agent 协议（ACP）"
            case .command: "命令行"
            case .openAI: "模型 API"
            case .codexRPC: "Codex App Server"
            }
        }
    }

    /// 未指定时兼容 0.2.0 的自定义命令，不自动向其追加参数。
    public var agent: AgentKind?
    public var effort = ""
    public var api = AgentAPI.chatCompletions
    public var backend: Backend = .acp
    /// 常驻 dsh：App 进程内只启动一个，所有分析复用。
    public var acpCommand: String = "dsh"
    public var acpArguments: [String] = ["--profile", "acp"]
    /// 每个会话创建后设置的模型（session/set_config_option 的 value）；为空则用 profile 默认模型。
    public var acpModel: String = "[\"deepseek-official\",\"deepseek-flash\"]"
    /// 命令行后端：提示词从 stdin 传入，回答从 stdout 读出。
    public var command: String = "dsh"
    public var arguments: [String] = ["--profile", "headless", "--permission-mode", "read-only", "--approval-policy", "never", "-"]
    /// OpenAI 兼容接口：POST {baseURL}/chat/completions。
    public var baseURL: String = "http://127.0.0.1:3425/v1"
    public var model: String = "deepseek/deepseek-flash"
    public var apiKey: String = ""
    /// apiKey 为空时从这个环境变量取。
    public var apiKeyEnv: String = "MAGPIE_GATEWAY_KEY"
    public var timeoutSeconds: Int = 300

    public init() {}

    public init(
        backend: Backend = .acp,
        acpCommand: String = "dsh",
        acpArguments: [String] = ["--profile", "acp"],
        acpModel: String = "[\"deepseek-official\",\"deepseek-flash\"]",
        command: String = "dsh",
        arguments: [String] = ["--profile", "headless", "--permission-mode", "read-only", "--approval-policy", "never", "-"],
        baseURL: String = "http://127.0.0.1:3425/v1",
        model: String = "deepseek/deepseek-flash",
        apiKey: String = "",
        apiKeyEnv: String = "MAGPIE_GATEWAY_KEY",
        timeoutSeconds: Int = 300
    ) {
        self.backend = backend
        self.acpCommand = acpCommand
        self.acpArguments = acpArguments
        self.acpModel = acpModel
        self.command = command
        self.arguments = arguments
        self.baseURL = baseURL
        self.model = model
        self.apiKey = apiKey
        self.apiKeyEnv = apiKeyEnv
        self.timeoutSeconds = timeoutSeconds
    }

    /// 老版本 config.json 没有 ai 字段或缺少某些键时，缺失项用默认值。
    public init(from decoder: Decoder) throws {
        let defaults = AIConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decodeIfPresent(AgentKind.self, forKey: .agent)
        effort = try container.decodeIfPresent(String.self, forKey: .effort) ?? ""
        api = try container.decodeIfPresent(AgentAPI.self, forKey: .api) ?? .chatCompletions
        backend = try container.decodeIfPresent(Backend.self, forKey: .backend) ?? defaults.backend
        acpCommand = try container.decodeIfPresent(String.self, forKey: .acpCommand) ?? defaults.acpCommand
        acpArguments = try container.decodeIfPresent([String].self, forKey: .acpArguments) ?? defaults.acpArguments
        acpModel = try container.decodeIfPresent(String.self, forKey: .acpModel) ?? defaults.acpModel
        command = try container.decodeIfPresent(String.self, forKey: .command) ?? defaults.command
        arguments = try container.decodeIfPresent([String].self, forKey: .arguments) ?? defaults.arguments
        baseURL = try container.decodeIfPresent(String.self, forKey: .baseURL) ?? defaults.baseURL
        model = try container.decodeIfPresent(String.self, forKey: .model) ?? defaults.model
        apiKey = try container.decodeIfPresent(String.self, forKey: .apiKey) ?? defaults.apiKey
        apiKeyEnv = try container.decodeIfPresent(String.self, forKey: .apiKeyEnv) ?? defaults.apiKeyEnv
        timeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? defaults.timeoutSeconds
    }

    public var backendTitle: String {
        if let agent {
            let title = backend == .openAI ? api.title : agent.title
            if agent == .dsh, backend == .acp, let parts = try? JSONDecoder().decode([String].self, from: Data(acpModel.utf8)),
               let model = parts.last { return title + " · " + model }
            return selectedModel.isEmpty ? title : title + " · " + selectedModel
        }
        switch backend {
        case .codexRPC: return "Codex App Server"
        case .acp:
            let trimmed = acpModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "常驻 dsh" }
            if trimmed == AIConfig().acpModel { return "常驻 dsh（DeepSeek-V4.1-Flash）" }
            if let data = trimmed.data(using: .utf8),
               let values = try? JSONSerialization.jsonObject(with: data) as? [Any],
               values.count >= 2,
               let second = values[1] as? String {
                return "常驻 dsh（\(second)）"
            }
            return "常驻 dsh（\(trimmed)）"
        case .command:
            return "命令行：\(command)"
        case .openAI:
            return "接口：\(model)"
        }
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    /// 默认扫描整个磁盘；完整磁盘访问权限不足时靠 privacySkipPaths 跳过读不了的系统目录。
    public var scanRoots: [String] = ["/"]
    /// 额外跳过的目录（绝对路径或 ~ 开头）。
    public var skipPaths: [String] = []
    /// 逐文件记录元数据的目录，默认仅记录大文件。
    public var fullIndexPaths: [String] = []
    /// 没有完全磁盘访问权限时跳过这些目录，避免触发系统隐私弹窗。
    public var privacySkipPaths: [String] = [
        "~/Desktop", "~/Documents", "~/Downloads", "~/Pictures/Photos Library.photoslibrary",
        "~/Music/Music", "~/Library/Mail", "~/Library/Messages", "~/Library/Safari",
        "~/Library/Containers", "~/Library/Group Containers", "~/Library/Application Support/AddressBook",
        "~/Library/Application Support/CallHistoryDB", "~/Library/Application Support/com.apple.TCC"
    ]
    /// 命中即不会被清理。
    public var protectedPaths: [String] = []
    public var deletionMode: DeletionMode = .trash
    /// 仅用于筛选可选规则。选择类型本身不授予清理权限。
    public var developerProfiles: [DeveloperProfile] = []
    public var ruleOverrides: [String: RuleOverride] = [:]
    public var customRules: [CleanupRule] = []
    /// 快照中记录的最小目录大小。
    public var snapshotMinBytes: Int64 = 20_000_000
    /// 变化低于该值的路径不参与增长归因。
    public var reportMinDeltaBytes: Int64 = 200_000_000
    /// 额外的 git 仓库搜索目录（扫描缓存之外）。
    public var gitSearchRoots: [String] = []
    /// 超大目录（读一次超过 2 秒或 5 万个条目）在增量扫描中的最短刷新间隔。
    public var slowDirRefreshHours: Int = 6
    public var patrol = PatrolPreferences()
    public var ai: AIConfig = AIConfig()
    public var savedAgents: [String: AIConfig] = [:]

    public init() {}

    public init(from decoder: Decoder) throws {
        let defaults = AppConfig()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scanRoots = try container.decodeIfPresent([String].self, forKey: .scanRoots) ?? defaults.scanRoots
        // 旧版本的默认扫描根是主目录；只有恰好是 ["~"] 时才迁移，用户手动设过的其他值保持不变。
        if scanRoots == ["~"] { scanRoots = ["/"] }
        skipPaths = try container.decodeIfPresent([String].self, forKey: .skipPaths) ?? defaults.skipPaths
        fullIndexPaths = try container.decodeIfPresent([String].self, forKey: .fullIndexPaths) ?? defaults.fullIndexPaths
        privacySkipPaths = try container.decodeIfPresent([String].self, forKey: .privacySkipPaths) ?? defaults.privacySkipPaths
        protectedPaths = try container.decodeIfPresent([String].self, forKey: .protectedPaths) ?? defaults.protectedPaths
        deletionMode = try container.decodeIfPresent(DeletionMode.self, forKey: .deletionMode) ?? defaults.deletionMode
        let profiles = try container.decodeIfPresent([String].self, forKey: .developerProfiles) ?? []
        developerProfiles = DeveloperProfile.allCases.filter { profiles.contains($0.rawValue) }
        ruleOverrides = try container.decodeIfPresent([String: RuleOverride].self, forKey: .ruleOverrides) ?? defaults.ruleOverrides
        customRules = try container.decodeIfPresent([CleanupRule].self, forKey: .customRules) ?? defaults.customRules
        snapshotMinBytes = try container.decodeIfPresent(Int64.self, forKey: .snapshotMinBytes) ?? defaults.snapshotMinBytes
        reportMinDeltaBytes = try container.decodeIfPresent(Int64.self, forKey: .reportMinDeltaBytes) ?? defaults.reportMinDeltaBytes
        gitSearchRoots = try container.decodeIfPresent([String].self, forKey: .gitSearchRoots) ?? defaults.gitSearchRoots
        slowDirRefreshHours = try container.decodeIfPresent(Int.self, forKey: .slowDirRefreshHours) ?? defaults.slowDirRefreshHours
        patrol = try container.decodeIfPresent(PatrolPreferences.self, forKey: .patrol) ?? defaults.patrol
        ai = try container.decodeIfPresent(AIConfig.self, forKey: .ai) ?? defaults.ai
        savedAgents = try container.decodeIfPresent([String: AIConfig].self, forKey: .savedAgents) ?? [:]
    }

    public static func load(from paths: AppPaths) -> AppConfig {
        guard let data = FileManager.default.contents(atPath: paths.config) else { return AppConfig() }
        return (try? JSONDecoder().decode(AppConfig.self, from: data)) ?? AppConfig()
    }

    public func save(to paths: AppPaths) throws {
        try paths.ensureExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let url = URL(fileURLWithPath: paths.config)
        try encoder.encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.config)
    }

    /// 实际生效的跳过名单：没有完全磁盘访问权限时加入隐私目录。
    public func effectiveSkipPaths() -> Set<String> {
        var result = Set(skipPaths.map(PathUtil.normalize))
        // 扫描 / 时必须跳过 /System/Volumes：/Users、/Applications 等是指向 Data 卷的
        // firmlink，和 /System/Volumes/Data/... 是同一份数据、同一个设备号，扫描器只靠
        // 设备号分辨不出来，不跳过会把 Data 卷算两遍。它下面的 VM、Preboot、Update 等
        // 则是独立的卷，本来也不该算进本卷的扫描结果。
        result.insert("/System/Volumes")
        if !Permissions.hasFullDiskAccess {
            result.formUnion(privacySkipPaths.map(PathUtil.normalize))
        }
        return result
    }
}

public enum Permissions {
    /// 能读 TCC 数据库所在目录即视为有完全磁盘访问权限。
    public static var hasFullDiskAccess: Bool {
        let probe = PathUtil.home + "/Library/Application Support/com.apple.TCC"
        return (try? FileManager.default.contentsOfDirectory(atPath: probe)) != nil
    }
}
