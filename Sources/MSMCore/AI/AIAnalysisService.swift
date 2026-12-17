import Foundation

/// AI 分析的入口：构建上下文 → 提示词 → 调用后端 → 解析 → 保存。
public struct AIAnalysisService: Sendable {
    let engine: Engine
    public let store: AIAnalysisStore

    /// 一个进程只保留一个常驻 Agent；command / arguments / 工作目录变化时关掉旧的再建新的。
    private static let acpRegistry = Locked<[String: ACPClient]>([:])

    public init(engine: Engine) {
        self.engine = engine
        store = AIAnalysisStore(paths: engine.paths)
    }

    init(engine: Engine, store: AIAnalysisStore) {
        self.engine = engine
        self.store = store
    }

    public func prompt(for path: String, inventory: GitInventory?) throws -> String {
        let context = try AIContextBuilder(engine: engine).build(path: path, inventory: inventory)
        return AIPrompt.render(context)
    }

    public func analyze(path: String, inventory: GitInventory?) async throws -> AIAnalysisResult {
        let context = try AIContextBuilder(engine: engine).build(path: path, inventory: inventory)
        let prompt = AIPrompt.render(context)
        let config = engine.config.ai
        let client = AIClient(config: config, workDirectory: engine.paths.aiWorkDirectory)
        let started = Date()
        let raw = try await client.complete(prompt)
        let reply = try AIResponseParser.parse(raw)
        let result = AIAnalysisResult(
            path: context.path,
            reply: reply,
            backend: config.backendTitle,
            analyzedAt: Date(),
            bytesAtAnalysis: context.bytes,
            durationSeconds: Date().timeIntervalSince(started)
        )
        store.save(result)
        return result
    }

    public func test() async throws -> (reply: String, seconds: Double) {
        let config = engine.config.ai
        let client = AIClient(config: config, workDirectory: engine.paths.aiWorkDirectory)
        let started = Date()
        let reply = try await client.complete("只回复 ok")
        return (reply.trimmingCharacters(in: .whitespacesAndNewlines), Date().timeIntervalSince(started))
    }

    // MARK: - 常驻 Agent

    static func sharedACPClient(config: AIConfig, workDirectory: String) -> ACPClient {
        let config = config.resolvedForLaunch
        let key = config.acpCommand + "\u{0}" + config.acpArguments.joined(separator: "\u{1F}") + "\u{0}" + workDirectory
        var discarded: [ACPClient] = []
        let client = acpRegistry.withValue { registry -> ACPClient in
            if let existing = registry[key] { return existing }
            discarded = Array(registry.values)
            registry.removeAll()
            let client = ACPClient(
                command: config.acpCommand,
                arguments: config.acpArguments,
                workDirectory: workDirectory,
                logPath: PathUtil.parent(workDirectory) + "/agent-acp.log"
            )
            registry[key] = client
            return client
        }
        if !discarded.isEmpty {
            DispatchQueue.global(qos: .utility).async { for old in discarded { old.shutdown() } }
        }
        return client
    }

    static func existingACPClient(config: AIConfig, workDirectory: String) -> ACPClient? {
        let config = config.resolvedForLaunch
        let key = config.acpCommand + "\u{0}" + config.acpArguments.joined(separator: "\u{1F}") + "\u{0}" + workDirectory
        return acpRegistry.withValue { $0[key] }
    }

    public static func shutdownSharedAI() {
        let clients = acpRegistry.withValue { registry -> [ACPClient] in
            let values = Array(registry.values)
            registry.removeAll()
            return values
        }
        for client in clients { client.shutdown() }
    }

    /// 只关闭某个工作目录下、由这份配置创建的常驻进程；别的实例不受影响。
    static func shutdownACPClient(config: AIConfig, workDirectory: String) {
        let config = config.resolvedForLaunch
        let key = config.acpCommand + "\u{0}" + config.acpArguments.joined(separator: "\u{1F}") + "\u{0}" + workDirectory
        let client = acpRegistry.withValue { $0.removeValue(forKey: key) }
        client?.shutdown()
    }

    public func warmUpAI() {
        guard engine.config.ai.backend == .acp else { return }
        Self.sharedACPClient(config: engine.config.ai, workDirectory: engine.paths.aiWorkDirectory).warmUp()
    }

    public func shutdownAI() {
        Self.shutdownSharedAI()
    }
}
