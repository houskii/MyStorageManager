import Foundation

/// CLI 和 App 共用的入口：持有数据库、配置和各个服务。
public final class Engine: @unchecked Sendable {
    public let paths: AppPaths
    public let store: Store
    public let cache: TreeCache
    public let sessions: SessionStore
    public let scanner: ScanService
    public let cleanups: CleanupStore
    public let aiStore: AIAnalysisStore
    public private(set) var config: AppConfig

    public init(paths: AppPaths = AppPaths()) throws {
        self.paths = paths
        config = AppConfig.load(from: paths)
        store = try Store(paths: paths)
        cache = TreeCache(store: store)
        sessions = SessionStore(store: store)
        scanner = ScanService(store: store, config: config)
        cleanups = CleanupStore(store: store)
        aiStore = AIAnalysisStore(paths: paths)
    }

    public func updateConfig(_ change: (inout AppConfig) -> Void) throws {
        let previous = config
        let previousAI = previous.ai
        var next = previous
        change(&next)
        // 设置页每次出现时给输入框赋初值也会走到这里；配置没变就不写文件。
        guard next != previous else { return }
        try next.save(to: paths)
        config = next
        scanner.config = next
        // 命令、参数或后端变了才重建常驻进程；只改模型不用重启（下次会话会设置）。
        let restartAI = previousAI.backend != config.ai.backend
            || previousAI.acpCommand != config.ai.acpCommand
            || previousAI.acpArguments != config.ai.acpArguments
        // 设置页每敲一个字都会走到这里：只在后台关掉旧进程，不立即拉起新的（下次分析时按需启动）。
        if restartAI, previousAI.backend == .acp {
            let workDirectory = paths.aiWorkDirectory
            DispatchQueue.global(qos: .utility).async {
                AIAnalysisService.shutdownACPClient(config: previousAI, workDirectory: workDirectory)
            }
        }
    }

    /// 路径大小：优先用扫描缓存（由 FSEvents 增量保持新鲜），不在缓存里的现场测量。
    public func sizeOf(_ path: String, preferCache: Bool = true, maxCacheAge: TimeInterval? = nil) -> (bytes: Int64, newest: Int64, fromCache: Bool) {
        var cacheUsable = preferCache
        if cacheUsable, let maxCacheAge {
            let scanAt = (try? cache.root(containing: path))??.scanAt
            cacheUsable = scanAt.map { Date().timeIntervalSince($0) <= maxCacheAge } ?? false
        }
        if cacheUsable, let node = try? cache.node(path: path), !node.nodeFlags.contains(.skipped) {
            return (node.totalBytes, node.newest, true)
        }
        guard let info = FileStat.lstat(path) else { return (0, 0, false) }
        if !info.isDirectory { return (info.allocatedBytes, info.modified, false) }
        if let measured = TreeScanner.measure(path) { return (measured.bytes, measured.newest, false) }
        return (0, 0, false)
    }

    public var rules: RuleEngine { RuleEngine(engine: self) }
    public var git: GitInventoryService { GitInventoryService(engine: self) }
    public var reports: ReportBuilder { ReportBuilder(engine: self) }
    public var cleaner: CleanupExecutor { CleanupExecutor(engine: self) }
    public var ai: AIAnalysisService { AIAnalysisService(engine: self, store: aiStore) }

    // MARK: - 常驻 AI

    /// App 启动时后台拉起常驻 dsh，让第一次分析不用等进程启动。
    public func warmUpAI() {
        ai.warmUpAI()
    }

    /// App 退出或 CLI 命令结束前关闭常驻 dsh。
    public func shutdownAI() {
        AIAnalysisService.shutdownSharedAI()
    }

    public func restartAI() {
        DispatchQueue.global(qos: .utility).async { [self] in
            AIAnalysisService.shutdownSharedAI()
            warmUpAI()
        }
    }

    /// 设置页显示常驻 dsh 的状态；尚未启动时返回未运行。
    public var aiClientStatus: (isRunning: Bool, pid: Int32?) {
        guard config.ai.backend == .acp,
              let client = AIAnalysisService.existingACPClient(config: config.ai, workDirectory: paths.aiWorkDirectory) else {
            return (false, nil)
        }
        return (client.isRunning, client.pid)
    }
}
