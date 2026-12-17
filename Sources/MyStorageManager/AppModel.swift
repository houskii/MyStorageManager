import AppKit
import Foundation
import MSMCore
import Observation

enum Page: String, CaseIterable, Identifiable {
    case disk, diff, git, history, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disk: "磁盘"
        case .diff: "快照对比"
        case .git: "Git 仓库"
        case .history: "历史"
        case .settings: "设置"
        }
    }

    var symbol: String {
        switch self {
        case .disk: "internaldrive"
        case .diff: "arrow.left.arrow.right"
        case .git: "arrow.triangle.branch"
        case .history: "clock.arrow.circlepath"
        case .settings: "gearshape"
        }
    }
}

/// 设置页要定位并短暂高亮的位置。
enum SettingsFocus: Hashable {
    case permission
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

/// 状态区「较上次」的基准：上一次扫描、1 天前、7 天前。
enum BaselineChoice: String, CaseIterable, Identifiable {
    case previous, day1, day7

    var id: String { rawValue }

    var title: String {
        switch self {
        case .previous: "上一次扫描"
        case .day1: "1 天前"
        case .day7: "7 天前"
        }
    }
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
    private var history = BackForwardHistory<NavEntry>()
    /// 磁盘表格的排序；放在这里，切换目录、切换页面再回来都保持。
    var diskSortOrder: [DiskSortComparator] = [DiskSortComparator(.bytes, order: .reverse)]
    /// 磁盘表格的筛选；同样在切换目录、切换页面后保持。
    var diskFilter = DiskFilter()

    var volume = VolumeInfo.of(PathUtil.home)
    var roots: [ScanRoot] = []

    var isScanning = false
    var scanPath = ""
    var scanProgress: ScanProgress?
    var lastOutcome: ScanOutcome?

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

    var inventory: GitInventory?
    var isRefreshingGit = false
    var gitProgress: String?

    var sessions: [ScanSession] = []
    var runs: [CleanupRunRecord] = []
    var latestSession: ScanSession?
    var baselineChoice: BaselineChoice = .previous
    private(set) var baselineSession: ScanSession?
    private(set) var baselineEntries: [String: SnapshotEntry] = [:]
    private(set) var baselineCandidates: [BaselineChoice: ScanSession] = [:]
    private var baselineGeneration = 0
    /// 当前缓存里因为权限没扫到的目录。磁盘页算增量时和基准快照里的跳过目录取并集。
    private(set) var skippedPaths = Set<String>()
    private(set) var skippedSizes: [String: Int64] = [:]

    /// 仓库内子项状态按目录缓存；一个目录只调用一次 git status。
    private(set) var gitEntryStatuses: [String: [String: GitEntryStatus]] = [:]
    private var gitStatusRequested = Set<String>()
    private(set) var ignoreSources: [String: String] = [:]
    private var ignoreSourceRequested = Set<String>()

    var aiResults: [String: AIAnalysisResult] = [:]
    /// 仍有效的「AI 建议删除」项 → 当前大小（取扫描缓存）。分析时记下的大小可能早已过时：
    /// 已经清理过、或统计口径变了（例如 APFS 克隆不再重复计算）。分析之后已按路径清理过的不再列出。
    var aiCurrentBytes: [String: Int64] = [:]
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

    var toast: String?
    var hasFullDiskAccess = Permissions.hasFullDiskAccess

    init() {
        do {
            let engine = try Engine()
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
        if !roots.isEmpty { evaluateRules() }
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
        // 常驻 dsh 在后台启动并握手；配置不是 ACP 时不做任何事。
        if let engine, engine.config.ai.backend == .acp { engine.warmUpAI() }
    }

    var reader: TreeCache? { readerStore.map(TreeCache.init(store:)) ?? engine?.cache }
    var readerCleanups: CleanupStore? { readerStore.map(CleanupStore.init(store:)) ?? engine?.cleanups }
    var config: AppConfig { engine?.config ?? AppConfig() }
    var primaryRoot: String? {
        let paths = roots.map(\.path)
        return config.scanRoots.map(PathUtil.normalize).first { paths.contains($0) } ?? paths.min { $0.count < $1.count }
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
        if let rule { selectedRuleID = rule }
        cleanupScope = PathUtil.normalize(scope ?? (rule == nil ? browserPath : (primaryRoot ?? "/")))
    }

    struct Cleanable {
        /// 「安全」规则的建议项：清理面板默认勾选。
        var safeBytes: Int64 = 0
        var safeItems = 0
        /// 「需确认」规则的建议项：默认不勾。
        var reviewBytes: Int64 = 0
        var reviewItems = 0
        var aiBytes: Int64 = 0
        var aiItems = 0
        /// 自定义清理项：默认不勾。
        var customBytes: Int64 = 0
        var customItems = 0
        /// 官方命令类规则（brew cleanup 等）：释放量执行后才知道，不计入金额。
        var commandRules = 0
        var total: Int64 { safeBytes + reviewBytes }
    }

    /// 能按路径直接清理的规则评估（已启用、不含官方命令类）。命令类的“候选”只是执行前后测量的目录，
    /// 它们的当前大小不等于能释放的空间，不能加进可清理金额。
    var pathEvaluations: [RuleEvaluation] {
        evaluations.filter { evaluation in
            if case .command = evaluation.rule.target { return false }
            return evaluation.rule.enabled
        }
    }

    /// 文件夹在默认模式下的释放量：有 partial 就只清旧的，否则整个删。
    func defaultBytes(of folder: CleanupFolder) -> Int64 {
        folder.partialPaths.isEmpty ? folder.wholeBytes : folder.partialBytes
    }

    func aiFolders(under scope: String) -> [CleanupFolder] {
        aiDeletionResults
            .filter { PathUtil.isSameOrAncestor(scope, of: $0.path) }
            .map { result in
                CleanupFolder(
                    path: result.path, ruleID: "ai.delete", ruleTitle: "AI 建议删除", risk: .safe,
                    wholeBytes: aiCurrentBytes[result.path] ?? 0, allowWhole: true, note: result.reply.summary
                )
            }
    }

    /// 某个目录下按规则（已启用、非高风险）和 AI 建议可清理的量，口径与清理面板一致。
    func cleanable(under scope: String) -> Cleanable {
        var result = Cleanable()
        for folder in ruleFolders where PathUtil.isSameOrAncestor(scope, of: folder.path) {
            let bytes = defaultBytes(of: folder)
            if folder.risk == .safe {
                result.safeBytes += bytes
                result.safeItems += 1
            } else {
                result.reviewBytes += bytes
                result.reviewItems += 1
            }
        }
        for folder in customFolders where PathUtil.isSameOrAncestor(scope, of: folder.path) {
            result.customBytes += defaultBytes(of: folder)
            result.customItems += 1
        }
        for folder in aiFolders(under: scope) {
            result.aiBytes += folder.wholeBytes
            result.aiItems += 1
            result.safeBytes += folder.wholeBytes
            result.safeItems += 1
        }
        for evaluation in evaluations where evaluation.rule.enabled {
            guard case .command = evaluation.rule.target else { continue }
            if evaluation.removable.contains(where: { PathUtil.isSameOrAncestor(scope, of: $0.path) }) {
                result.commandRules += 1
            }
        }
        return result
    }

    // MARK: - 仓库内状态

    struct RepositoryContext {
        var clone: GitClone
        var worktree: GitWorktree
    }

    /// 包含某路径的最深工作区。
    func repository(containing path: String) -> RepositoryContext? {
        guard let inventory else { return nil }
        var best: RepositoryContext?
        for clone in inventory.allClones {
            for worktree in clone.worktrees where worktree.exists {
                if PathUtil.isSameOrAncestor(worktree.path, of: path) {
                    if best == nil || worktree.path.count > best!.worktree.path.count {
                        best = RepositoryContext(clone: clone, worktree: worktree)
                    }
                }
            }
        }
        return best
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
            await MainActor.run { self.gitEntryStatuses[path] = statuses }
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
        roots = (try? engine.cache.roots()) ?? []
        sessions = (try? engine.sessions.sessions(limit: 200)) ?? []
        runs = (try? engine.cleanups.runs(limit: 200)) ?? []
        aiResults = Dictionary(engine.ai.store.all().map { ($0.path, $0) }, uniquingKeysWith: { a, b in
            a.analyzedAt >= b.analyzedAt ? a : b
        })
        reloadAIDeletion()
        if inventory == nil { inventory = engine.git.cachedInventory() }
        rebuildFolderCaches()
        reloadSkippedPaths()
        reloadBaseline()
        reloadReport()
    }

    /// 规则评估或配置变化后重建一次文件夹和自定义路径索引，磁盘表只读缓存。
    private func rebuildFolderCaches() {
        guard let engine else {
            ruleFolders = []
            customFolders = []
            customRulePaths = []
            customRulesByPath = [:]
            return
        }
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

    /// 后台读一次缓存里的跳过目录；扫描结束或改配置后刷新。
    func reloadSkippedPaths() {
        guard let reader else {
            skippedPaths = []
            skippedSizes = [:]
            return
        }
        Task.detached {
            let entries = (try? reader.flaggedNodes(.skipped)) ?? []
            var paths = Set<String>()
            var sizes: [String: Int64] = [:]
            for entry in entries {
                guard entry.path != "/System/Volumes", !entry.node.nodeFlags.contains(.mountPoint) else { continue }
                paths.insert(entry.path)
                sizes[entry.path] = entry.node.totalBytes
            }
            let newPaths = paths
            let newSizes = sizes
            await MainActor.run {
                self.skippedPaths = newPaths
                self.skippedSizes = newSizes
            }
        }
    }

    /// 解析三种「较上次」基准，并只加载当前选中的那一份快照条目。
    func reloadBaseline() {
        guard let engine, let root = primaryRoot else {
            latestSession = nil
            baselineSession = nil
            baselineEntries = [:]
            baselineCandidates = [:]
            return
        }
        let latest = try? engine.sessions.latest(root: root)
        latestSession = latest
        var candidates: [BaselineChoice: ScanSession] = [:]
        if let latest {
            candidates[.previous] = try? engine.sessions.previous(of: latest)
        }
        let now = Date()
        candidates[.day1] = try? engine.sessions.session(root: root, atOrBefore: now.addingTimeInterval(-86_400))
        candidates[.day7] = try? engine.sessions.session(root: root, atOrBefore: now.addingTimeInterval(-7 * 86_400))
        baselineCandidates = candidates
        let chosen = candidates[baselineChoice]
        baselineSession = chosen
        baselineGeneration += 1
        let generation = baselineGeneration
        guard let chosen else {
            baselineEntries = [:]
            return
        }
        Task.detached {
            let entries = (try? engine.sessions.entries(of: chosen.id)) ?? [:]
            await MainActor.run {
                guard generation == self.baselineGeneration else { return }
                self.baselineEntries = entries
            }
        }
    }

    func setBaseline(_ choice: BaselineChoice) {
        guard baselineCandidates[choice] != nil else { return }
        baselineChoice = choice
        reloadBaseline()
    }

    var baselineLabel: String {
        guard let session = baselineSession else { return baselineChoice.title }
        return "\(baselineChoice.title)（\(Format.dateTime(session.finishedAt))）"
    }

    func reloadReport() {
        guard let engine else { return }
        let evaluations = evaluations.isEmpty ? nil : evaluations
        let inventory = inventory
        Task.detached {
            do {
                let report = try engine.reports.report(evaluations: evaluations, inventory: inventory)
                await MainActor.run {
                    self.report = report
                    self.reportError = nil
                }
            } catch {
                await MainActor.run {
                    self.report = nil
                    self.reportError = error.localizedDescription
                }
            }
        }
    }

    func compare(from: ScanSession, to: ScanSession) async -> ScanReport? {
        guard let engine else { return nil }
        let evaluations = evaluations
        let inventory = inventory
        return await Task.detached {
            try? engine.reports.report(root: to.root, from: from, to: to, evaluations: evaluations.isEmpty ? nil : evaluations, inventory: inventory)
        }.value
    }

    /// 读两份快照并在后台构建差异，切换 from / to 时不阻塞主线程。
    func snapshotDiff(from: ScanSession, to: ScanSession, threshold: Int64) async -> SnapshotDiff? {
        guard let engine else { return nil }
        return await Task.detached {
            let before = (try? engine.sessions.entries(of: from.id)) ?? [:]
            let after = (try? engine.sessions.entries(of: to.id)) ?? [:]
            return SnapshotDiff(before: before, after: after, root: to.root, threshold: threshold)
        }.value
    }

    // MARK: - 扫描

    func scan(path: String? = nil, full: Bool = false) {
        guard let engine, !isScanning else { return }
        let target = PathUtil.normalize(path ?? primaryRoot ?? config.scanRoots.first ?? "/")
        isScanning = true
        cleanupResult = nil
        toast = nil
        scanPath = target
        scanProgress = ScanProgress(phase: "准备")
        Task.detached {
            do {
                let outcome = try engine.scanner.scan(path: target, forceFull: full) { progress in
                    Task { @MainActor in self.scanProgress = progress }
                }
                await MainActor.run {
                    self.lastOutcome = outcome
                    self.isScanning = false
                    self.scanProgress = nil
                    self.toast = "\(PathUtil.display(target)) \(outcome.mode == .full ? "全量扫描" : "增量刷新")完成，用时 \(Format.duration(outcome.duration))"
                    self.reloadLocal()
                }
            } catch {
                await MainActor.run {
                    self.isScanning = false
                    self.scanProgress = nil
                    self.toast = "扫描失败：\(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - 规则

    func evaluateRules() {
        guard let engine, !isEvaluating else { return }
        isEvaluating = true
        Task.detached {
            let result = engine.rules.evaluateAll(onlyEnabled: false) { title in
                Task { @MainActor in self.evaluatingTitle = title }
            }
            await MainActor.run {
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
        reevaluate(ruleID: ruleID)
    }

    func addCustomRule(path: String) {
        guard let engine else { return }
        let normalized = PathUtil.normalize(path)
        if customRulePaths.contains(normalized) {
            toast = "已在自定义清理项中"
            return
        }
        let rule = CleanupRule(
            id: "custom." + UUID().uuidString.prefix(8).lowercased(), title: PathUtil.lastComponent(normalized), ecosystem: "自定义",
            category: .custom, risk: .review, summary: PathUtil.display(normalized), recovery: "用户手动加入的路径。",
            target: .paths([PathUtil.display(normalized)]), isCustom: true
        )
        try? engine.updateConfig { $0.customRules.append(rule) }
        rebuildFolderCaches()
        reevaluate(ruleID: rule.id)
        toast = "已加入自定义清理项"
    }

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
                    self.reloadAIDeletion()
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

    var aiDeletionResults: [AIAnalysisResult] {
        aiResults.values
            .filter { $0.reply.verdict == .delete && aiCurrentBytes[$0.path] != nil }
            .sorted { $0.analyzedAt > $1.analyzedAt }
    }

    func reloadAIDeletion() {
        guard let engine else { return }
        let deletions = aiResults.values.filter { $0.reply.verdict == .delete }
        guard !deletions.isEmpty else {
            aiCurrentBytes = [:]
            return
        }
        let cleaned = (try? engine.cleanups.successfulItems()) ?? []
        var current: [String: Int64] = [:]
        for result in deletions {
            if cleaned.contains(where: { $0.item.path == result.path && $0.date > result.analyzedAt }) { continue }
            guard let node = try? reader?.node(path: result.path) else { continue }
            current[result.path] = node.totalBytes
        }
        aiCurrentBytes = current
    }

    // MARK: - 清理

    func execute(_ plan: CleanupPlan, mode: DeletionMode) {
        guard engine != nil, !plan.items.isEmpty else { return }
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
            let result = try? engine.cleaner.execute(plan, mode: mode) { progress in
                Task { @MainActor in self.cleanupProgress = progress }
            }
            let touchesGit = plan.items.contains { if case .git = $0.action { return true } else { return false } }
            let inventory = touchesGit ? engine.git.refresh() : nil
            await MainActor.run {
                self.isCleaning = false
                self.cleanupProgress = nil
                self.cleaningTitle = nil
                self.cleaningStartedAt = nil
                if let inventory { self.inventory = inventory }
                if result == nil { self.toast = "清理失败" }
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
        toast = nil
    }

    var completedCleanup: CleanupResult? {
        isCleaning ? nil : cleanupResult
    }

    func updateConfig(_ change: (inout AppConfig) -> Void) {
        try? engine?.updateConfig(change)
        rebuildFolderCaches()
    }

    func importLuma() {
        guard let engine else { return }
        do {
            let summary = try LumaImport.run(engine: engine)
            toast = "导入 \(summary.imported) 条 LumaSweeper 记录，跳过 \(summary.skipped) 条"
            reloadLocal()
        } catch {
            toast = error.localizedDescription
        }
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
