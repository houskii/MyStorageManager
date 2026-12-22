import AppKit
import IOKit.ps
import Foundation
import MSMCore
import Observation
import os

enum Page: String, CaseIterable, Identifiable {
    case disk, diff, git, history, profiles, cleanup, custom, watch, cli, storage, agent, patrol, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disk: "磁盘空间"
        case .diff: "快照对比"
        case .git: "Git 仓库"
        case .history: "历史与习惯"
        case .profiles: "开发类型"
        case .cleanup: "清理候选"
        case .custom: "自定义清理项"
        case .watch: "我的关注"
        case .cli: "CLI 预览"
        case .storage: "扫描与快照"
        case .agent: "整盘分析"
        case .patrol: "自定义巡检"
        case .settings: "设置与更新"
        }
    }

    var symbol: String {
        switch self {
        case .disk: "internaldrive"
        case .diff: "arrow.left.arrow.right"
        case .git: "arrow.triangle.branch"
        case .history: "clock.arrow.circlepath"
        case .profiles: "shippingbox"
        case .cleanup: "paintbrush"
        case .custom: "tag"
        case .watch: "star"
        case .cli: "terminal"
        case .storage: "externaldrive.badge.timemachine"
        case .agent: "sparkles"
        case .patrol: "slider.horizontal.3"
        case .settings: "gearshape"
        }
    }
}

/// 设置页要定位并短暂高亮的位置。
enum SettingsFocus: Hashable {
    case permission, ai
}

struct NavEntry: Equatable {
    var page: Page
    var path: String
    var selection: String?

    /// 只比较位置：选中项不同不算换位置。
    static func == (lhs: NavEntry, rhs: NavEntry) -> Bool {
        lhs.page == rhs.page && lhs.path == rhs.path
    }
}

enum BaselineChoice: String, CaseIterable, Identifiable {
    case previous, day1, day3, day7, day14, day30

    var id: String { rawValue }
    var days: Int? { Int(rawValue.dropFirst(3)) }
    var title: String { days.map { "近 \($0) 天" } ?? "较上次" }
}

struct ManualCleanupItem: Identifiable, Hashable {
    let path: String
    let name: String
    let bytes: Int64
    let isDirectory: Bool
    var id: String { path }
}

/// App 的全部状态。重活都在后台线程，结果回到主线程。
@MainActor
@Observable
final class AppModel {
    let engine: Engine?
    /// 独立的只读连接：后台写缓存时界面查询不被阻塞。
    private let readerStore: Store?
    var startupError: String?

    var page: Page = .disk
    var browserPath: String = PathUtil.home
    var diskSelection: Set<String> = []
    var gitFocus: String?
    var settingsFocus: SettingsFocus?
    let diffState = SnapshotDiffState()
    var selectedRuleID: String?
    /// 非空时弹出清理面板，只列这个目录下的可清理项。
    var cleanupScope: String?
    var editingPaths = [String]()
    var manualCleanupQueue: [ManualCleanupItem] = []
    private(set) var manualCleanupPaths = Set<String>()
    var pendingLock: String?
    var lockBusy = false
    private var history = BackForwardHistory<NavEntry>()
    /// 磁盘表格的排序；放在这里，切换目录、切换页面再回来都保持。
    var diskSortOrder: [DiskSortComparator] = [DiskSortComparator(.bytes, order: .reverse)]
    /// 磁盘表格的筛选；同样在切换目录、切换页面后保持。
    var diskFilter = DiskFilter()

    var volume = VolumeInfo.of(PathUtil.home)
    var roots: [ScanRoot] = []

    var isScanning = false
    var isCancellingScan = false
    var scanPath = ""
    var scanProgress: ScanProgress?
    var lastOutcome: ScanOutcome?
    /// 当前主扫描根是否处于待校准状态（从数据库 `scan_pending` 同步，主工作台与状态栏均实时感知）。
    var pendingCalibrationReason: String?
    /// 当前扫描是否为分批校准，用于区分取消后的提示文案与状态展示。
    var scanIsCalibration = false
    @ObservationIgnored private let scanCancelLock = OSAllocatedUnfairLock(initialState: false)

    var report: ScanReport?
    var reportError: String?

    var evaluations: [RuleEvaluation] = []
    var isEvaluating = false
    var evaluatingTitle: String?
    var evaluatedAt: Date?
    /// 按文件夹拼好的规则建议。`RuleEngine.folders` 会规范化和排序所有路径，不能每行都重算。
    private(set) var ruleFolders: [CleanupFolder] = []
    private(set) var customFolders: [CleanupFolder] = []
    private var customRulePaths = Set<String>()
    private var customRulesByPath: [String: CleanupRule] = [:]
    private(set) var normalizedProtectedPaths: [String] = []

    // 不让 SwiftUI 的每个行闭包都捕获并比较一整份重新构建的 Git 路径字典。
    private(set) var gitMarks: [String: String] = [:]
    @ObservationIgnored private var worktreesByPath: [String: RepositoryContext] = [:]
    var inventory: GitInventory? {
        didSet {
            gitMarks = makeGitMarks()
            var map: [String: RepositoryContext] = [:]
            for clone in inventory?.allClones ?? [] {
                for worktree in clone.worktrees where worktree.exists {
                    map[worktree.path] = RepositoryContext(clone: clone, worktree: worktree)
                }
            }
            worktreesByPath = map
        }
    }
    private func makeGitMarks() -> [String: String] {
        var marks = [String: String]()
        var counts = [String: Int]()
        for clone in inventory?.allClones ?? [] {
            for worktree in clone.worktrees where worktree.exists {
                let dirty = worktree.modifiedCount + worktree.untrackedCount
                let suffix = dirty > 0 ? " · \(dirty) 修改" : ""
                marks[worktree.path] = (worktree.isMain ? "Git" : "worktree") + suffix
                var p = PathUtil.parent(worktree.path)
                while p != "/" && !p.isEmpty {
                    counts[p, default: 0] += 1
                    p = PathUtil.parent(p)
                }
            }
        }
        for (path, count) in counts where marks[path] == nil { marks[path] = "\(count) 个 Git 仓库" }
        return marks
    }
    var isRefreshingGit = false
    var gitProgress: String?

    var sessions: [ScanSession] = []
    private(set) var snapshotRevision = 0
    private(set) var deletingSnapshots = false
    var removalError: String?
    var runs: [CleanupRunRecord] = []
    var latestSession: ScanSession?
    var baselineChoice: BaselineChoice = .day7
    private(set) var baselineSession: ScanSession?
    private(set) var baselineCandidates: [BaselineChoice: ScanSession] = [:]
    /// 仓库内子项状态按目录缓存；一个目录只调用一次 git status。
    private(set) var gitEntryStatuses: [String: [String: GitEntryStatus]] = [:]
    private var gitStatusRequested = Set<String>()
    @ObservationIgnored private var pendingGitStatuses: [String: [String: GitEntryStatus]] = [:]
    @ObservationIgnored private var gitFlushTask: Task<Void, Never>?
    private(set) var ignoreSources: [String: String] = [:]
    private var ignoreSourceRequested = Set<String>()

    private(set) var verdictRevision = 0
    var aiResults: [String: AIAnalysisResult] = [:] {
        didSet { verdictRevision += 1 }
    }
    var aiRunning: [String: Date] = [:]
    var aiErrors: [String: String] = [:]

    var isCleaning = false
    var cleanupProgress: CleanupProgress?
    /// 正在执行的清理：标题和开始时间，用于进度横幅。
    var cleaningTitle: String?
    var cleaningStartedAt: Date?
    /// 清理进行中时新确认的清理按顺序排队，不再禁用按钮。
    var cleanupQueue: [(plan: CleanupPlan, mode: DeletionMode)] = []
    var cleanupResult: CleanupResult?

    var toast: String? {
        didSet {
            if let text = toast, !text.isEmpty {
                let isErr = text.contains("失败") || text.contains("错误") || text.contains("无法")
                let isPos = text.contains("完成") || text.contains("已保存") || text.contains("已复制") || text.contains("已加入") || text.contains("已锁定") || text.contains("已解除")
                postTransient(text, isPositive: isPos && !isErr, autoDismiss: !isErr)
            } else if transientNotice?.id.hasPrefix("legacy-toast:") == true {
                transientNotice = nil
            }
        }
    }
    /// 统一 4 级通知体系：L2 需恢复横幅、L3 降级微标、L4 瞬态底部胶囊与最近事件历史。
    var activeBanners: [AppNotice] = []
    var degradedNotices: [AppNotice] = []
    var transientNotice: AppNotice?
    var noticeHistory: [AppNotice] = []
    @ObservationIgnored private var transientDismissTask: Task<Void, Never>?
    var hasFullDiskAccess = Permissions.hasFullDiskAccess

    /// 关闭主窗口后是否在顶部状态栏后台驻留（默认开启，保障凌晨 03:00 定时巡检与实时监控）。
    var keepRunningInMenuBar: Bool = UserDefaults.standard.object(forKey: "keepRunningInMenuBar") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(keepRunningInMenuBar, forKey: "keepRunningInMenuBar")
        }
    }
    var mainWindowVisible = true
    @ObservationIgnored private var backgroundSchedulerTask: Task<Void, Never>?

    func startBackgroundScheduler() {
        guard backgroundSchedulerTask == nil else { return }
        backgroundSchedulerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshVolumeInfo()
                self?.checkSchedule()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    func refreshVolumeInfo() {
        volume = VolumeInfo.of(primaryRoot ?? PathUtil.home)
    }

    init(paths: AppPaths = AppPaths()) {
        do {
            let engine = try Engine(paths: paths)
            self.engine = engine
            readerStore = try? Store(paths: engine.paths)
        } catch {
            engine = nil
            readerStore = nil
            startupError = error.localizedDescription
        }
        if let raw = ProcessInfo.processInfo.environment["MSM_PAGE"], let page = Page(rawValue: raw) { self.page = page }
        let openCleanupOnLaunch = ProcessInfo.processInfo.environment["MSM_PAGE"] == "cleanup"
        if let path = ProcessInfo.processInfo.environment["MSM_BROWSE"] { browserPath = PathUtil.normalize(path) }
        selectedRuleID = ProcessInfo.processInfo.environment["MSM_RULE"]
        reloadLocal()
        // 没指定浏览路径时从扫描根（默认是 /）开始看整个磁盘。
        if ProcessInfo.processInfo.environment["MSM_BROWSE"] == nil, let root = primaryRoot { browserPath = root }
        // 开发用：启动时选中某一项（逗号分隔可多选），用于截图核对检查器。
        if let raw = ProcessInfo.processInfo.environment["MSM_SELECT"] {
            diskSelection = Set(raw.split(separator: ",").map { PathUtil.normalize(String($0)) })
        }
        // 已有扫描缓存时先评估一次规则，磁盘页的检查器和清理页一打开就有结论。
        if !roots.isEmpty || !config.customRules.isEmpty { evaluateRules() }
        rebuildFolderCaches()
        if openCleanupOnLaunch { openCleanup() }
        // 开发用：启动时在 Git 页定位并展开某个工作区所在的仓库，用于截图核对。
        if let raw = ProcessInfo.processInfo.environment["MSM_GIT_FOCUS"] {
            page = .git
            gitFocus = PathUtil.normalize(raw)
        }
        // 开发用：MSM_CYCLE_PAGES=git,disk 启动 8 秒后按顺序反复切换标签，配合 sample 测切换耗时。
        if let raw = ProcessInfo.processInfo.environment["MSM_CYCLE_PAGES"] {
            let order = raw.split(separator: ",").compactMap { Page(rawValue: String($0)) }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(8))
                for _ in 0..<6 {
                    for next in order {
                        page = next
                        try? await Task.sleep(for: .milliseconds(1500))
                    }
                }
            }
        }

    }

    var reader: TreeCache? { readerStore.map(TreeCache.init(store:)) ?? engine?.cache }
    var readerSessions: SessionStore? { readerStore.map(SessionStore.init(store:)) ?? engine?.sessions }
    var readerCleanups: CleanupStore? { readerStore.map(CleanupStore.init(store:)) ?? engine?.cleanups }
    @ObservationIgnored private var preferenceRefresh: Task<Void, Never>?
    private var configRevision = 0 { didSet { verdictRevision += 1 } }
    var config: AppConfig {
        _ = configRevision
        return engine?.config ?? AppConfig()
    }

    var watched: [String] { config.patrol.watchedPaths }
    func isWatched(_ path: String) -> Bool { watched.contains(path) }

    func toggleWatch(_ path: String) {
        var paths = watched
        if paths.contains(path) { paths.removeAll { $0 == path } }
        else if !path.contains("\n") { paths.append(path) }
        updateConfig { $0.patrol.watch = paths.joined(separator: "\n") }
    }

    var primaryRoot: String? {
        let paths = roots.map(\.path)
        return config.scanRoots.map(PathUtil.normalize).first { paths.contains($0) } ?? paths.min { $0.count < $1.count }
    }

    var diskRoot: String? {
        roots.filter { PathUtil.isSameOrAncestor($0.path, of: browserPath) }
            .max { $0.path.count < $1.path.count }?.path ?? primaryRoot
    }

    // MARK: - 导航

    var canGoBack: Bool { history.canGoBack(from: currentEntry) }
    var canGoForward: Bool { history.canGoForward(from: currentEntry) }

    private var currentEntry: NavEntry {
        NavEntry(page: page, path: browserPath, selection: diskSelection.first)
    }

    /// 先把当前位置压入后退栈、清空前进栈，再切换；只换选中项时不入栈。
    func navigate(page newPage: Page? = nil, path newPath: String? = nil, select newSelection: String? = nil) {
        let targetPage = newPage ?? page
        let targetPath = newPath.map(PathUtil.normalize) ?? browserPath
        let current = currentEntry
        // 页面和路径都没变：只更新选中项。
        if targetPage == current.page, targetPath == current.path {
            if let newSelection {
                diskSelection = [newSelection]
            } else if newPath != nil {
                diskSelection.removeAll()
            }
            return
        }
        let selection: String? = if let newSelection {
            newSelection
        } else if newPath != nil {
            nil
        } else {
            current.selection
        }
        history.visit(from: current, to: NavEntry(page: targetPage, path: targetPath, selection: selection))
        page = targetPage
        browserPath = targetPath
        diskSelection = selection.map { [$0] } ?? []
    }

    func goBack() {
        guard let entry = history.back(from: currentEntry) else { return }
        apply(entry)
    }

    func goForward() {
        guard let entry = history.forward(from: currentEntry) else { return }
        apply(entry)
    }

    /// 磁盘页回到上一级目录，到扫描根为止。
    func goUp() {
        guard page == .disk else { return }
        if let root = primaryRoot, PathUtil.isSameOrAncestor(root, of: browserPath), browserPath == root { return }
        let parent = PathUtil.parent(browserPath)
        guard parent != browserPath else { return }
        navigate(path: parent)
    }

    /// 从其他页跳到磁盘页：浏览它的父目录并选中它。
    func reveal(inDisk path: String) {
        let normalized = PathUtil.normalize(path)
        navigate(page: .disk, path: PathUtil.parent(normalized), select: normalized)
    }

    private func apply(_ entry: NavEntry) {
        page = entry.page
        browserPath = entry.path
        diskSelection = entry.selection.map { [$0] } ?? []
    }

    /// 打开清理面板：默认范围是当前浏览的目录；指定规则时展开并定位到它。
    func openCleanup(scope: String? = nil, rule: String? = nil) {
        selectedRuleID = rule
        navigate(page: .cleanup)
        cleanupScope = PathUtil.normalize(scope ?? (rule == nil ? browserPath : (primaryRoot ?? "/")))
    }

    /// 文件夹在默认模式下的释放量：有 partial 就只清旧的，否则整个删。
    func defaultBytes(of folder: CleanupFolder) -> Int64 {
        folder.partialPaths.isEmpty ? folder.wholeBytes : folder.partialBytes
    }

    // MARK: - 仓库内状态

    struct RepositoryContext {
        var clone: GitClone
        var worktree: GitWorktree
    }

    /// 包含某路径的最深工作区（沿父链 O(深度) 查哈希表，避免每次点击遍历全部仓库）。
    func repository(containing path: String) -> RepositoryContext? {
        guard !worktreesByPath.isEmpty else { return nil }
        var p = path
        while !p.isEmpty {
            if let hit = worktreesByPath[p] { return hit }
            if p == "/" { break }
            p = PathUtil.parent(p)
        }
        return nil
    }

    func gitStatus(for path: String, in directory: String) -> GitEntryStatus? {
        guard let statuses = gitEntryStatuses[directory] else { return nil }
        return statuses[PathUtil.lastComponent(path)]
    }

    /// 进入仓库内目录时后台取一次；结果按目录缓存，失败也记为空，不重复调用。
    func loadGitStatuses(for directory: String) {
        let path = PathUtil.normalize(directory)
        guard !gitStatusRequested.contains(path) else { return }
        guard let repo = repository(containing: path), let engine else { return }
        gitStatusRequested.insert(path)
        Task.detached {
            let statuses = engine.git.entryStatuses(in: path, repoRoot: repo.worktree.path)
            await MainActor.run {
                self.pendingGitStatuses[path] = statuses
                guard self.gitFlushTask == nil else { return }
                self.gitFlushTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(150))
                    self.gitFlushTask = nil
                    guard !self.pendingGitStatuses.isEmpty else { return }
                    let batch = self.pendingGitStatuses
                    self.pendingGitStatuses.removeAll(keepingCapacity: true)
                    self.gitEntryStatuses.merge(batch) { _, new in new }
                }
            }
        }
    }

    func ignoreSource(for path: String, repoRoot: String) -> String? {
        ignoreSources[path]
    }

    func loadIgnoreSource(for path: String, repoRoot: String) {
        let normalized = PathUtil.normalize(path)
        guard !ignoreSourceRequested.contains(normalized), let engine else { return }
        guard repository(containing: normalized) != nil else { return }
        ignoreSourceRequested.insert(normalized)
        Task.detached {
            let source = engine.git.ignoreSource(path: normalized, repoRoot: repoRoot)
            await MainActor.run { self.ignoreSources[normalized] = source }
        }
    }

    /// 在 Git 页定位某个工作区；高亮由 GitView 定时取消。
    func focusGit(worktree path: String) {
        gitFocus = PathUtil.normalize(path)
        navigate(page: .git)
    }

    /// 跳到设置页的权限区；高亮由 SettingsView 定时取消。
    func focusPermissionSettings() {
        navigate(page: .settings)
        settingsFocus = .permission
    }

    // MARK: - 本地数据

    func reloadLocal() {
        guard let engine else { return }
        volume = VolumeInfo.of(PathUtil.home)
        hasFullDiskAccess = Permissions.hasFullDiskAccess
        // 使用独立只读连接读取，避免后台扫描持有主写库锁时卡死主线程。
        roots = (try? reader?.roots()) ?? []
        sessions = (try? readerSessions?.sessions(limit: -1)) ?? []
        runs = (try? readerCleanups?.runs(limit: 200)) ?? []
        let activeRoot = primaryRoot ?? config.scanRoots.first ?? "/"
        pendingCalibrationReason = try? readerSessions?.pendingCalibration(root: activeRoot)
        syncCalibrationBanner(root: activeRoot)
        aiResults = Dictionary(engine.ai.store.all().map { ($0.path, $0) }, uniquingKeysWith: { a, b in
            a.analyzedAt >= b.analyzedAt ? a : b
        })
        if inventory == nil { inventory = engine.git.cachedInventory() }
        rebuildFolderCaches()
        reloadBaseline()
        reloadReport()
    }

    /// 规则评估或配置变化后重建一次文件夹和自定义路径索引，磁盘表只读缓存。
    private func rebuildFolderCaches() {
        verdictRevision += 1
        guard let engine else {
            ruleFolders = []
            customFolders = []
            customRulePaths = []
            customRulesByPath = [:]
            normalizedProtectedPaths = []
            return
        }
        normalizedProtectedPaths = engine.config.protectedPaths.map { PathUtil.normalize($0).lowercased() }
        ruleFolders = engine.rules.folders(from: evaluations.filter { !$0.rule.isCustom })
        customFolders = engine.rules.folders(from: evaluations.filter(\.rule.isCustom))
        customRulesByPath = [:]
        for rule in engine.config.customRules {
            guard case .paths(let paths) = rule.target else { continue }
            for path in paths {
                customRulesByPath[PathUtil.normalize(path)] = rule
            }
        }
        customRulePaths = Set(customRulesByPath.keys)
    }

    func removeSnapshots(_ request: SnapshotRemoval) {
        guard let engine, !deletingSnapshots, !isScanning, !isCleaning else {
            removalError = "请等待当前任务完成后重试"
            return
        }
        deletingSnapshots = true
        removalError = nil
        Task {
            defer { deletingSnapshots = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try engine.sessions.deleteSnapshots(request)
                }.value
            } catch {
                removalError = error.localizedDescription
                if (try? engine.sessions.sessions(limit: -1)) == sessions { return }
            }
            // 也处理确认期间 CLI 已更改列表的情况，旧的异步分析不可覆盖新结果。
            pendingPatrol = nil
            resetPatrol()
            report = nil
            reportError = nil
            lastOutcome = nil
            cleanupResult = nil
            let comparedIDs = [diffState.fromID, diffState.toID].compactMap { $0 }
            snapshotRevision += 1
            reloadLocal()
            let activeRoot = diskRoot
            let missing = comparedIDs.contains { id in !sessions.contains { $0.id == id } }
            let canCompare = sessions.lazy.filter { $0.root == activeRoot }.prefix(2).count == 2
            if missing || !canCompare {
                diffState.comparing = false
                diffState.fromID = nil
                diffState.toID = nil
                diffState.changesOnly = false
                if diskFilter.delta != .all { diskFilter.delta = .all }
                if let key = diskSortOrder.first?.key, !canCompare && (key == .delta || key == .contribution) {
                    diskSortOrder = [.init(.bytes, order: .reverse)]
                }
            }
        }
    }

    func reloadBaseline() {
        guard let root = primaryRoot else {
            latestSession = nil
            baselineSession = nil
            baselineCandidates = [:]
            return
        }
        // 直接基于内存中的全量 sessions（已按 finishedAt DESC, id DESC 排序）计算，不在主线程查询数据库。
        let rootSessions = sessions.filter { $0.root == root }
        let latest = rootSessions.first
        if diffState.toID == latestSession?.id, latestSession?.id != latest?.id {
            diffState.toID = nil
            diffState.fromID = nil
        }
        latestSession = latest
        var candidates: [BaselineChoice: ScanSession] = [:]
        if let latest {
            // 若最新快照只是单次手动/规则清理生成的缓存回写快照（dirs_read == 0），
            // 「较上次」跳过中间清理快照，直接锚定到清理前上一次真实扫描，避免删一个目录把原本的整盘增长对比顶掉。
            let isCleanupOnly: (ScanSession) -> Bool = { s in
                s.directoriesRead == 0 && (s.note?.contains("清理后快照") == true)
            }
            let realScans = rootSessions.filter { !isCleanupOnly($0) }
            if isCleanupOnly(latest), let baseReal = realScans.first(where: { $0.finishedAt < latest.finishedAt }),
               let previousReal = realScans.first(where: { $0.finishedAt < baseReal.finishedAt }) {
                candidates[.previous] = previousReal
            } else {
                candidates[.previous] = rootSessions.first { $0.finishedAt < latest.finishedAt }
            }
            let calendar = Calendar.current
            for option in BaselineChoice.allCases {
                guard let days = option.days,
                      let start = calendar.date(byAdding: .day, value: 1 - days, to: calendar.startOfDay(for: latest.finishedAt)) else { continue }
                let dayStart = calendar.date(byAdding: .day, value: -1, to: start) ?? start
                let daily = rootSessions.first { $0.scheduled && $0.finishedAt >= dayStart && $0.finishedAt < start }
                let cutoff = start.addingTimeInterval(-0.001)
                candidates[option] = daily ?? rootSessions.first { $0.finishedAt <= cutoff }
            }
        }
        if candidates[baselineChoice] == nil && candidates[.previous] != nil { baselineChoice = .previous }
        baselineCandidates = candidates
        let chosen = candidates[baselineChoice]
        baselineSession = chosen
    }

    func setBaseline(_ choice: BaselineChoice) {
        guard baselineCandidates[choice] != nil else { return }
        baselineChoice = choice
        diffState.toID = nil
        diffState.fromID = nil
        reloadBaseline()
    }

    private var reportGeneration = 0
    private var patrolGeneration = 0
    private var pendingPatrol: Int64?
    private var lastAttempt: Date?
    var advice: DiskAdvice?
    private var adviceKey: [Int64] = []
    var patrolText = ""
    var patrolBusy = false
    var patrolError: String?

    func checkSchedule() {
        let prefs = config.patrol
        guard !isScanning, !isCleaning, !deletingSnapshots, !patrolBusy, page != .cleanup,
              prefs.due(lastAttempt: lastAttempt, lastScan: latestSession?.finishedAt) else { return }
        if prefs.powerOnly != false {
            guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue(),
                  source as String == kIOPSACPowerValue else { return }
        }
        if prefs.idleOnly != false {
            let input: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel, .rightMouseDown, .leftMouseDragged]
            guard input.allSatisfy({ CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= 120 }) else { return }
        }
        lastAttempt = Date()
        guard let root = config.scanRoots.first else { return }
        scan(path: root, scheduled: true)
    }

    func askAgent() {
        guard let advice, let engine, !patrolBusy else { return }
        let prompt = advice.prompt
        let client = AIClient(config: config.ai, workDirectory: engine.paths.aiWorkDirectory)
        patrolBusy = true
        patrolError = nil
        let generation = patrolGeneration
        Task {
            defer {
                patrolBusy = false
                runPendingPatrol()
            }
            do {
                let reply = try await client.complete(prompt)
                if generation == patrolGeneration { patrolText = advice.resolve(reply) }
            } catch {
                if generation == patrolGeneration { patrolError = error.localizedDescription }
            }
        }
    }

    private func runPendingPatrol() {
        guard let pendingPatrol, advice?.session.id == pendingPatrol, !patrolBusy else { return }
        self.pendingPatrol = nil
        if config.patrol.autoAI { askAgent() }
    }

    private func resetPatrol() {
        patrolGeneration += 1
        advice = nil
        adviceKey = []
        patrolText = ""
        patrolError = nil
    }

    private func refreshAdvice() {
        guard let engine, let latestSession else { return }
        let key = [latestSession.id, runs.first { !$0.isRunning }?.id ?? -1, Int64(runs.count)]
        guard key != adviceKey else { return }
        resetPatrol()
        adviceKey = key
        let token = patrolGeneration
        Task.detached {
            do {
                let value = try DiskAdvice.read(root: latestSession.root, engine: engine)
                await MainActor.run {
                    guard token == self.patrolGeneration else { return }
                    self.advice = value
                    self.runPendingPatrol()
                }
            } catch {
                await MainActor.run {
                    guard token == self.patrolGeneration else { return }
                    self.adviceKey = []
                    self.patrolError = error.localizedDescription
                }
            }
        }
    }

    func reloadReport() {
        reportGeneration += 1
        let generation = reportGeneration
        guard let engine else { return }
        guard latestSession != nil else { report = nil; reportError = nil; return }
        refreshAdvice()

        let evaluations = evaluations.isEmpty ? nil : evaluations
        let inventory = inventory
        Task.detached {
            do {
                let report = try engine.reports.report(evaluations: evaluations, inventory: inventory)
                await MainActor.run {
                    guard generation == self.reportGeneration else { return }
                    self.report = report
                    self.reportError = nil
                }
            } catch {
                await MainActor.run {
                    guard generation == self.reportGeneration else { return }
                    self.report = nil
                    self.reportError = error.localizedDescription
                }
            }
        }
    }

    // MARK: - 扫描

    func cancelScan() {
        guard isScanning, !isCancellingScan else { return }
        isCancellingScan = true
        scanCancelLock.withLock { $0 = true }
    }

    func scan(path: String? = nil, full: Bool = false, scheduled: Bool = false) {
        guard let engine, !isScanning, !isCleaning, !deletingSnapshots else { return }
        let target = PathUtil.normalize(path ?? config.scanRoots.first ?? primaryRoot ?? "/")
        let startingCalibration = !full && ((try? readerSessions?.pendingCalibration(root: target)) != nil)
        scanCancelLock.withLock { $0 = false }
        isScanning = true
        isCancellingScan = false
        scanIsCalibration = startingCalibration
        cleanupResult = nil
        transientNotice = nil
        dismissBanner(id: "scan-error:\(target)")
        scanPath = target
        scanProgress = ScanProgress(phase: startingCalibration ? "准备分批校准" : (full ? "准备全量扫描" : "准备增量刷新"))
        let cancelCheck: @Sendable () -> Bool = { [scanCancelLock] in
            scanCancelLock.withLock { $0 }
        }
        Task.detached(priority: scheduled ? .utility : .userInitiated) {
            let report: (ScanProgress) -> Void = { progress in
                Task { @MainActor in self.scanProgress = progress }
            }
            do {
                let hadPending = (try? engine.sessions.pendingCalibration(root: target)) != nil
                let outcome: ScanOutcome
                do {
                    outcome = try engine.scanner.scan(
                        path: target, forceFull: full, scheduled: scheduled, progress: report, isCancelled: cancelCheck
                    )
                } catch let cancelled as ScanCancelled {
                    throw cancelled
                } catch {
                    // 无论是用户手动扫描还是凌晨电源空闲定时扫描，首次触发事件缺口标记时均自动无缝转入单遍分批校准，
                    // 避免把未校准状态和报错甩给第二天白天的用户。
                    let nowPending = (try? engine.sessions.pendingCalibration(root: target)) != nil
                    if !hadPending && nowPending {
                        await MainActor.run { self.scanIsCalibration = true }
                        report(ScanProgress(phase: "变更记录有缺口，转入分批校准"))
                        outcome = try engine.scanner.scan(
                            path: target, forceFull: full, scheduled: scheduled, progress: report, isCancelled: cancelCheck
                        )
                    } else {
                        throw error
                    }
                }
                await MainActor.run {
                    self.lastOutcome = outcome
                    self.isScanning = false
                    self.isCancellingScan = false
                    self.scanIsCalibration = false
                    self.scanProgress = nil
                    self.updateDegradedNotices(from: outcome)
                    if !scheduled {
                        let kind = outcome.mode == .full ? "全量校准" : "增量刷新"
                        let summary = "\(PathUtil.display(target)) \(kind)完成（\(Format.duration(outcome.duration))）"
                        self.postTransient(summary, isPositive: true, autoDismiss: true)
                    }
                    let wasEmpty = self.roots.isEmpty
                    if target == (self.primaryRoot ?? target) {
                        self.resetPatrol()
                        self.pendingPatrol = outcome.session?.id
                    }
                    self.reloadLocal()
                    if wasEmpty { self.browserPath = self.primaryRoot ?? target }
                    self.evaluateRules()
                }
            } catch is ScanCancelled {
                await MainActor.run {
                    let wasCalibration = self.scanIsCalibration
                    self.isScanning = false
                    self.isCancellingScan = false
                    self.scanIsCalibration = false
                    self.scanProgress = nil
                    self.reloadLocal()
                    self.postTransient(
                        wasCalibration ? "已暂停校准，进度已保存，可随时继续" : "已取消本次扫描，保留上次有效快照",
                        isPositive: false,
                        autoDismiss: true
                    )
                }
            } catch {
                await MainActor.run {
                    self.isScanning = false
                    self.isCancellingScan = false
                    self.scanIsCalibration = false
                    self.scanProgress = nil
                    self.reloadLocal()
                    self.resetPatrol()
                    self.refreshAdvice()
                    let isPending = self.pendingCalibrationReason != nil
                    if !isPending {
                        let title = scheduled ? "定时扫描未完成" : "扫描未完成"
                        self.postBanner(AppNotice(
                            id: "scan-error:\(target)",
                            severity: .actionable,
                            title: title,
                            detail: error.localizedDescription,
                            actionTitle: "重试扫描",
                            action: .retryScan
                        ))
                    }
                }
            }
        }
    }

    // MARK: - 统一 4 级通知与恢复动作

    private func syncCalibrationBanner(root: String) {
        let id = "calibration:\(root)"
        if let reason = pendingCalibrationReason {
            let notice = AppNotice(
                id: id,
                severity: .actionable,
                title: "目录缓存需要校准（仍显示最近有效快照）",
                detail: "\(reason)。校准会按顶层目录分批扫描并保留进度，支持随时暂停续跑。",
                actionTitle: "开始校准",
                action: .startCalibration
            )
            if let idx = activeBanners.firstIndex(where: { $0.id == id }) {
                activeBanners[idx] = notice
            } else {
                activeBanners.insert(notice, at: 0)
            }
        } else {
            activeBanners.removeAll { $0.id == id }
        }
    }

    private func updateDegradedNotices(from outcome: ScanOutcome) {
        var list: [AppNotice] = []
        if !outcome.deferred.isEmpty {
            let preview = outcome.deferred.prefix(3).map(PathUtil.display).joined(separator: "、")
            let notice = AppNotice(
                id: "degraded:slow-dirs",
                severity: .degraded,
                title: "\(outcome.deferred.count) 个超大目录沿用缓存",
                detail: "以下目录条目极大，\(config.slowDirRefreshHours) 小时冷却期内暂沿用上次统计（\(preview)），冷却结束后下次增量会自动补刷，不影响当前快照。",
                actionTitle: "查看扫描详情",
                action: .openStorage
            )
            list.append(notice)
            recordHistory(notice)
        }
        if let missing = outcome.unavailableDirectories, missing > 0, !hasFullDiskAccess {
            let notice = AppNotice(
                id: "degraded:denied-dirs",
                severity: .degraded,
                title: "\(missing) 个目录因权限未展开",
                detail: "授予「完全磁盘访问权限」后可完整统计受保护目录的空间占用。",
                actionTitle: "打开权限设置",
                action: .openPermissionSettings
            )
            list.append(notice)
            recordHistory(notice)
        }
        degradedNotices = list
    }

    func postBanner(_ notice: AppNotice) {
        if let idx = activeBanners.firstIndex(where: { $0.id == notice.id }) {
            activeBanners[idx] = notice
        } else {
            activeBanners.append(notice)
        }
        recordHistory(notice)
    }

    func dismissBanner(id: String) {
        activeBanners.removeAll { $0.id == id }
    }

    func postTransient(_ message: String, isPositive: Bool = false, autoDismiss: Bool = true) {
        let notice = AppNotice(
            id: "legacy-toast:\(UUID().uuidString)",
            severity: .transient,
            title: message,
            isPositive: isPositive
        )
        transientNotice = notice
        recordHistory(notice)
        transientDismissTask?.cancel()
        if autoDismiss {
            let noticeID = notice.id
            transientDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(4))
                guard !Task.isCancelled, self?.transientNotice?.id == noticeID else { return }
                self?.transientNotice = nil
                if self?.toast == message { self?.toast = nil }
            }
        }
    }

    private func recordHistory(_ notice: AppNotice) {
        if noticeHistory.first?.title == notice.title && noticeHistory.first?.detail == notice.detail {
            return
        }
        noticeHistory.insert(notice, at: 0)
        if noticeHistory.count > 30 {
            noticeHistory.removeLast(noticeHistory.count - 30)
        }
    }

    func perform(_ action: NoticeAction) {
        switch action {
        case .startCalibration, .retryScan:
            scan()
        case .openPermissionSettings:
            openFullDiskAccessSettings()
        case .openStorage:
            navigate(page: .storage)
        case .openProfiles:
            navigate(page: .profiles)
        case .openCleanup:
            openCleanup(scope: primaryRoot ?? "/")
        }
    }

    // MARK: - 规则

    private var evaluateAgain = false

    func evaluateRules() {
        guard let engine else { return }
        if isEvaluating { evaluateAgain = true; return }
        isEvaluating = true
        Task.detached {
            let result = engine.rules.evaluateAll(onlyEnabled: true) { title in
                Task { @MainActor in self.evaluatingTitle = title }
            }
            await MainActor.run {
                if self.evaluateAgain {
                    self.evaluateAgain = false
                    self.isEvaluating = false
                    self.evaluateRules()
                    return
                }
                self.evaluations = result
                self.rebuildFolderCaches()
                self.isEvaluating = false
                self.evaluatingTitle = nil
                self.evaluatedAt = Date()
                self.reloadReport()
            }
        }
    }

    func reevaluate(ruleID: String) {
        guard let engine, let rule = engine.rules.rule(id: ruleID) else { return }
        Task.detached {
            let evaluation = engine.rules.evaluate(rule)
            await MainActor.run {
                if let index = self.evaluations.firstIndex(where: { $0.rule.id == ruleID }) {
                    self.evaluations[index] = evaluation
                } else {
                    self.evaluations.append(evaluation)
                }
                self.rebuildFolderCaches()
            }
        }
    }

    func setOverride(_ ruleID: String, _ change: (inout RuleOverride) -> Void) {
        guard let engine else { return }
        var override = engine.config.ruleOverrides[ruleID] ?? RuleOverride()
        change(&override)
        try? engine.updateConfig { $0.ruleOverrides[ruleID] = override }
        configRevision += 1
        reevaluate(ruleID: ruleID)
    }

    func editRules(_ paths: [String]) {
        let normalized = paths.map(PathUtil.normalize)
        guard !normalized.isEmpty else { return }
        editingPaths = normalized
    }

    func dismissRuleEditor() {
        editingPaths = []
    }

    func canQueueForCleanup(_ row: DiskRow) -> Bool {
        !row.removed && !row.isSkipped && !isLocked(row.path) && row.name != ".git" && aiResults[row.path]?.reply.verdict != .forbid
    }

    func isQueuedForCleanup(_ path: String) -> Bool {
        if manualCleanupPaths.contains(path) { return true }
        return manualCleanupPaths.contains { PathUtil.isAncestor($0, of: path) }
    }

    var manualCleanupTotalBytes: Int64 {
        manualCleanupQueue.reduce(Int64(0)) { $0 + $1.bytes }
    }

    func addToCleanupQueue(_ rows: [DiskRow]) {
        let eligible = rows.filter { canQueueForCleanup($0) }
        guard !eligible.isEmpty else {
            toast = "所选项目受保护或不可清理"
            return
        }
        var items = manualCleanupQueue
        var added = 0
        for row in eligible {
            let path = PathUtil.normalize(row.path)
            if items.contains(where: { $0.path == path || PathUtil.isAncestor($0.path, of: path) }) {
                continue
            }
            items.removeAll { PathUtil.isAncestor(path, of: $0.path) }
            items.append(ManualCleanupItem(path: path, name: row.name, bytes: row.bytes, isDirectory: row.isDirectory))
            added += 1
        }
        manualCleanupQueue = items
        manualCleanupPaths = Set(items.map(\.path))
        if added > 0 {
            toast = "已加入待清理（共 \(items.count) 项）"
        } else {
            toast = "所选项目已在待清理清单中"
        }
    }

    func removeFromCleanupQueue(_ paths: [String]) {
        let targets = paths.map(PathUtil.normalize)
        manualCleanupQueue.removeAll { item in
            targets.contains { $0 == item.path || PathUtil.isAncestor($0, of: item.path) }
        }
        manualCleanupPaths = Set(manualCleanupQueue.map(\.path))
    }

    func clearCleanupQueue() {
        manualCleanupQueue = []
        manualCleanupPaths = []
    }

    func manualCleanupPlan() -> CleanupPlan {
        let top = manualCleanupQueue.filter { item in
            !manualCleanupQueue.contains { PathUtil.isAncestor($0.path, of: item.path) }
        }
        return CleanupPlan(title: "待清理清单（\(top.count) 项）", items: top.map { item in
            PlanItem(id: "path:" + item.path, title: item.name, ruleID: customRule(for: item.path)?.id,
                     action: .removePath(item.path), estimatedBytes: item.bytes, risk: .review,
                     reason: "手动加入待清理清单", alwaysDelete: false)
        })
    }

    func addCustomRule(path: String) { editRules([path]) }

    func customRule(for path: String) -> CleanupRule? {
        // 调用方传的都是缓存/列表里的规范路径，这里不再逐行 normalize。
        customRulesByPath[path]
    }

    func isCustom(_ path: String) -> Bool { customRulePaths.contains(path) }

    func toggleCustom(_ path: String) {
        if let rule = customRule(for: path) {
            removeCustomRule(rule.id)
            toast = "已移出自定义清理项"
        } else {
            addCustomRule(path: path)
        }
    }

    func removeCustomRule(_ id: String) {
        guard let engine else { return }
        configRevision += 1
        try? engine.updateConfig { $0.customRules.removeAll { $0.id == id } }
        evaluations.removeAll { $0.rule.id == id }
        rebuildFolderCaches()
    }

    // MARK: - Git

    func refreshGit() {
        guard let engine, !isRefreshingGit else { return }
        isRefreshingGit = true
        Task.detached {
            let inventory = engine.git.refresh { message in
                Task { @MainActor in self.gitProgress = message }
            }
            await MainActor.run {
                self.inventory = inventory
                self.isRefreshingGit = false
                self.gitProgress = nil
                self.reloadReport()
            }
        }
    }

    func gitPreview(_ operation: GitOperation) async -> GitActionPreview? {
        guard let engine else { return nil }
        return await Task.detached { GitActions(engine: engine).preview(operation) }.value
    }

    // MARK: - AI

    func analyze(path rawPath: String) {
        guard let engine else { return }
        let path = PathUtil.normalize(rawPath)
        guard aiRunning[path] == nil else { return }
        aiRunning[path] = Date()
        aiErrors[path] = nil
        let inventory = inventory
        Task.detached {
            do {
                let result = try await engine.ai.analyze(path: path, inventory: inventory)
                await MainActor.run {
                    self.aiRunning.removeValue(forKey: path)
                    self.aiResults[path] = result
                    self.toast = "AI 分析完成：\(result.reply.verdict.title)"
                }
            } catch {
                await MainActor.run {
                    self.aiRunning.removeValue(forKey: path)
                    self.aiErrors[path] = error.localizedDescription
                    self.toast = "AI 分析失败：\(error.localizedDescription)"
                }
            }
        }
    }

    var aiStatus: (isRunning: Bool, pid: Int32?) {
        engine?.aiClientStatus ?? (false, nil)
    }

    func restartAI() {
        engine?.restartAI()
    }

    // MARK: - 清理

    func execute(_ plan: CleanupPlan, mode: DeletionMode) {
        guard engine != nil, !plan.items.isEmpty else { return }
        guard !deletingSnapshots else { toast = "请等待快照删除完成"; return }
        guard !lockBusy else { toast = "请等待保护锁操作完成"; return }
        guard !isScanning else {
            toast = "扫描完成后再清理"
            return
        }
        removeFromCleanupQueue(plan.items.map { $0.action.primaryPath })
        if isCleaning {
            cleanupQueue.append((plan, mode))
            toast = "已加入清理队列，前面还有 \(cleanupQueue.count) 个任务"
            return
        }
        start(plan, mode: mode)
    }

    private func start(_ plan: CleanupPlan, mode: DeletionMode) {
        guard let engine else { return }
        isCleaning = true
        cleaningTitle = plan.title
        cleaningStartedAt = Date()
        cleanupResult = nil
        Task.detached {
            let outcome = Result {
                try engine.cleaner.execute(plan, mode: mode) { progress in
                    Task { @MainActor in self.cleanupProgress = progress }
                }
            }
            let result = try? outcome.get()
            let touchesGit = plan.items.contains { if case .git = $0.action { return true } else { return false } }
            let inventory = touchesGit ? engine.git.refresh() : nil
            await MainActor.run {
                self.isCleaning = false
                self.cleanupProgress = nil
                self.cleaningTitle = nil
                self.cleaningStartedAt = nil
                if let inventory { self.inventory = inventory }
                if case .failure(let error) = outcome { self.toast = "清理失败 " + error.localizedDescription }
                if self.cleanupQueue.isEmpty {
                    self.cleanupResult = result
                    self.reloadLocal()
                    if !self.evaluations.isEmpty { self.evaluateRules() }
                } else {
                    // 队列里还有任务：不弹结果框打断，结果在历史 → 清理记录里看。
                    if let result { self.toast = "「\(result.run.title)」完成，移除 \(Format.bytes(result.run.removedBytes))；继续下一个" }
                    self.reloadLocal()
                    let next = self.cleanupQueue.removeFirst()
                    self.start(next.plan, mode: next.mode)
                }
            }
        }
    }

    func deletionMode() -> DeletionMode { config.deletionMode }

    /// 完成状态区右侧「知道了」：回到空闲。
    func dismissStatus() {
        cleanupResult = nil
        transientNotice = nil
        transientDismissTask?.cancel()
        toast = nil
    }

    var completedCleanup: CleanupResult? {
        isCleaning ? nil : cleanupResult
    }

    func updateConfig(_ change: (inout AppConfig) -> Void) {
        let old = config.patrol
        let rootsChangedFrom = config.scanRoots
        do { try engine?.updateConfig(change) }
        catch { toast = error.localizedDescription }
        configRevision += 1
        normalizedProtectedPaths = config.protectedPaths.map { PathUtil.normalize($0).lowercased() }
        if config.scanRoots != rootsChangedFrom { reloadBaseline() }
        if config.patrol != old {
            resetPatrol()
            preferenceRefresh?.cancel()
            preferenceRefresh = Task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { reloadReport() }
            }
        }
        rebuildFolderCaches()
    }

    // MARK: - 杂项

    func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        toast = "已复制"
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// 用户在系统设置里改完权限回到 App 时，重新读一次；扫描仍按上一次的权限状态走的，需要重扫。
    func refreshFullDiskAccess() {
        hasFullDiskAccess = Permissions.hasFullDiskAccess
    }
}
