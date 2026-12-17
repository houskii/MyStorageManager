import Foundation

public enum AgentKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case codex, claude, trae, dsh, agy, custom
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .trae: "TRAE CLI"
        case .dsh: "dsh"
        case .agy: "Antigravity · agy"
        case .custom: "自定义"
        }
    }

    var binaries: [String] {
        switch self {
        case .trae: ["traecli", "trae-cli", "traex"]
        case .custom: []
        default: [rawValue]
        }
    }

    public var backends: [AIConfig.Backend] {
        switch self {
        case .codex: [.command, .codexRPC, .openAI]
        case .claude: [.command, .openAI]
        case .trae, .dsh: [.acp, .command, .openAI]
        case .agy: [.command, .acp, .openAI]
        case .custom: [.openAI, .command, .acp, .codexRPC]
        }
    }

    public var defaultAPI: AgentAPI {
        switch self {
        case .codex: .responses
        case .claude: .anthropic
        case .agy: .gemini
        default: .chatCompletions
        }
    }

    public func preset(path: String? = nil, backend: AIConfig.Backend? = nil, api: AgentAPI? = nil) -> AIConfig {
        var c = AIConfig()
        c.agent = self
        c.backend = backend ?? backends[0]
        c.command = path ?? binaries.first ?? ""
        c.acpCommand = c.command
        c.acpModel = ""
        c.model = ""
        c.acpArguments = []
        c.arguments = []
        c.api = api ?? defaultAPI
        c.baseURL = c.api.defaultBaseURL
        c.apiKeyEnv = c.api.defaultKeyEnv
        switch self {
        case .codex, .trae:
            c.arguments = ["exec", "--sandbox", "read-only", "--ephemeral", "--skip-git-repo-check", "-"]
            if self == .trae {
                c.acpArguments = ["acp", "serve", "-c", "sandbox_mode=\"read-only\"", "-c", "approval_policy=\"never\""]
            }
        case .claude:
            c.arguments = ["--print", "--output-format", "json", "--no-session-persistence", "--permission-mode", "dontAsk", "--tools", ""]
        case .dsh:
            c.acpArguments = ["--profile", "acp"]
            c.arguments = ["--profile", "headless", "--permission-mode", "read-only", "--approval-policy", "never", "-"]
        case .agy:
            c.acpArguments = ["acp", "--sandbox", "--disable-telemetry"]
            c.arguments = ["--input-format", "stream-json", "--output-format", "stream-json", "--disable-slash-commands", "--mode", "plan", "--sandbox"]
        case .custom: break
        }
        switch c.backend {
        case .codexRPC: c.arguments = ["app-server", "--listen", "stdio://"]
        case .openAI:
            c.model = c.api.models.first ?? ""
            if c.api == .chatCompletions && self == .dsh {
                c.baseURL = "https://api.deepseek.com"
                c.apiKeyEnv = "DEEPSEEK_API_KEY"
                c.model = "deepseek-v4-flash"
            } else if c.api == .chatCompletions && self == .trae {
                // TRAE 自有登录仅供本地工具使用。外部接口需明确指定，不能猜测服务地址。
                c.baseURL = ""
                c.model = ""
                c.apiKeyEnv = ""
            }
        default: break
        }
        return c
    }
}

public enum AgentDiscovery {
    /// 仅在安装位置查找可执行文件。发现期间不运行任何命令，也不读取账号或会话文件。
    public static func find(home: String = PathUtil.home, path: String = ProcessInfo.processInfo.environment["PATH"] ?? "") -> [AgentKind:String] {
        let fm = FileManager.default
        var folders = path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        folders += [".local/bin", "bin", ".npm-global/bin", ".bun/bin", ".cargo/bin", ".volta/bin",
                    ".local/share/mise/shims", ".asdf/shims", "Library/pnpm", ".antigravity/bin", ".trae/bin"].map { home + "/" + $0 }
        for parent in [home + "/.nvm/versions/node", home + "/.local/share/fnm/node-versions"] {
            let entries = (try? fm.contentsOfDirectory(atPath: parent)) ?? []
            folders += entries.sorted { $0.localizedStandardCompare($1) == .orderedDescending }.prefix(30).map {
                parent + "/" + $0 + (parent.hasSuffix("node-versions") ? "/installation/bin" : "/bin")
            }
        }
        folders += ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/Applications/Codex.app/Contents/Resources",
                    home + "/Applications/Codex.app/Contents/Resources"]
        var result: [AgentKind:String] = [:]
        var seen = Set<String>()
        for dir in folders where seen.insert(dir).inserted {
            for kind in AgentKind.allCases where result[kind] == nil {
                for name in kind.binaries {
                    let file = PathUtil.join(dir, name)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: file, isDirectory: &isDir), !isDir.boolValue,
                          fm.isExecutableFile(atPath: file) else { continue }
                    result[kind] = file
                    break
                }
            }
        }
        return result
    }

    public static func recommend(_ found: [AgentKind:String], current: AIConfig) -> AgentKind? {
        let kind = current.kind
        if found[kind] != nil { return kind }
        return AgentKind.allCases.first { found[$0] != nil }
    }
}

extension AIConfig {
    public var kind: AgentKind {
        if let agent { return agent }
        if backend == .openAI { return .custom }
        if backend == .codexRPC { return .codex }
        let name = PathUtil.lastComponent(executable)
        return AgentKind.allCases.first { $0.binaries.contains(name) && $0.backends.contains(backend) } ?? .custom
    }

    public var executable: String {
        get { backend == .acp ? acpCommand : command }
        set {
            if backend == .acp { acpCommand = newValue } else { command = newValue }
        }
    }

    public var launchArguments: [String] {
        get { backend == .acp ? acpArguments : arguments }
        set {
            if backend == .acp { acpArguments = newValue } else { arguments = newValue }
        }
    }

    public var selectedModel: String {
        get { backend == .acp ? acpModel : model }
        set {
            if backend == .acp { acpModel = newValue } else { model = newValue }
        }
    }

    public var profileKey: String {
        kind.rawValue + "." + backend.rawValue + (backend == .openAI ? "." + api.rawValue : "")
    }

    public var modelChoices: [String] {
        if backend == .openAI {
            if api == .chatCompletions && kind == .dsh { return ["deepseek-v4-flash", "deepseek-v4-pro"] }
            return api.models
        }
        if backend == .codexRPC { return [] }
        switch kind {
        case .codex: return ["gpt-5.4", "gpt-5.4-mini", "gpt-5.3-codex"]
        case .claude: return ["sonnet", "opus", "haiku"]
        case .dsh: return backend == .acp ? [AIConfig().acpModel] : []
        default: return []
        }
    }

    public var effortChoices: [String] {
        if backend == .openAI { return api.efforts(baseURL: baseURL) }
        if backend == .acp { return [] }
        switch kind {
        case .claude: return ["low", "medium", "high", "xhigh", "max"]
        case .codex, .trae: return ["low", "medium", "high", "xhigh"]
        case .agy: return ["none", "low", "medium", "high", "xhigh", "max"]
        default: return []
        }
    }

    public var resolvedForLaunch: AIConfig {
        var result = self
        guard backend != .openAI else { return result }
        if executable.hasPrefix("~/") {
            result.executable = PathUtil.normalize(executable)
        } else if !executable.contains("/"), kind.binaries.contains(executable),
                  let found = AgentDiscovery.find()[kind] {
            result.executable = found
        }
        return result
    }

    /// 每一项是独立的 argv，不经 shell 展开。自定义程序用占位符指定自己的参数格式。
    public func commandArguments() throws -> [String] {
        guard let agent else { return arguments }
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
        var flags = [String]()
        let hasModel = arguments.contains { $0.contains("{model}") }
        let hasEffort = arguments.contains { $0.contains("{effort}") }
        if !model.isEmpty && !hasModel {
            guard agent != .dsh, agent != .custom else { throw MSMError("请在参数中加入 {model} 或使用 Agent 默认模型") }
            flags += ["--model", model]
        }
        if !effort.isEmpty && !hasEffort {
            switch agent {
            case .codex, .trae:
                guard effortChoices.contains(effort) else { throw MSMError("当前工具不支持这个思考强度") }
                flags += ["-c", "model_reasoning_effort=\"\(effort)\""]
            case .agy, .claude: flags += ["--effort", effort]
            case .dsh, .custom: throw MSMError("请在参数中加入 {effort} 或使用 Agent 默认强度")
            }
        }
        let params = arguments.map { $0.replacingOccurrences(of: "{model}", with: model).replacingOccurrences(of: "{effort}", with: effort) }
        if params.last == "-" { return Array(params.dropLast()) + flags + ["-"] }
        return params + flags
    }
}

extension AppConfig {
    public mutating func selectAgent(_ next: AIConfig) {
        if ai.profileKey != next.profileKey { savedAgents[ai.profileKey] = ai }
        savedAgents.removeValue(forKey: next.profileKey)
        if ai.profileKey != next.profileKey || (ai.backend == .openAI
            ? ai.baseURL != next.baseURL
            : ai.executable != next.executable || ai.launchArguments != next.launchArguments) {
            patrol.autoAI = false
        }
        ai = next
    }
}
