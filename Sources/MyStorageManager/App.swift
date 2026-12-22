import AppKit
import Combine
import MSMCore
import SwiftUI

@main
struct MyStorageManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("MyStorageManager", id: "main") {
            RootView()
                .environment(model)
                .frame(minWidth: 1080, minHeight: 650)
                .onAppear {
                    AppDelegate.sharedModel = model
                    model.mainWindowVisible = true
                    model.startBackgroundScheduler()
                }
        }
        .defaultSize(width: 1420, height: 870)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { Updates.shared.check() }.disabled(Updates.shared.updater == nil)
            }
            CommandMenu("扫描") {
                Button("增量刷新") { model.scan() }.keyboardShortcut("r")
                Button("全量重扫") { model.scan(full: true) }.keyboardShortcut("r", modifiers: [.command, .shift])
            }
            CommandMenu("前往") {
                Button("返回") { model.goBack() }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(!model.canGoBack)
                Button("前进") { model.goForward() }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(!model.canGoForward)
                Divider()
                Button("上一级") { model.goUp() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(model.page != .disk)
            }
        }

        // macOS 状态栏常驻监控中枢：点红灯关闭主窗口后仍保活定时巡检、FSEvents 与随时呼出控制面板。
        MenuBarExtra {
            MenuBarHubView()
                .environment(model)
                .onAppear {
                    AppDelegate.sharedModel = model
                    model.startBackgroundScheduler()
                }
        } label: {
            MenuBarLabelView()
                .environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var sharedModel: AppModel?
    /// 鼠标侧键由当前窗口的 RootView 接管：true 为前进。
    static var sideButtonHandler: ((Bool) -> Void)?
    /// 磁盘页激活时把 Ctrl+左键 当作多选切换（避免被 .contextMenu 劫持；真右键 .rightMouseDown 不受影响）。
    static var isDiskPageActive = false
    static var lastLeftClickHadControl = false
    private var sideButtonMonitor: Any?
    private var controlClickMonitor: Any?
    private var windowCloseObserver: NSObjectProtocol?
    private var windowOpenObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = Updates.shared
        NSApp.setActivationPolicy(.regular)
        switch ProcessInfo.processInfo.environment["MSM_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        if ProcessInfo.processInfo.environment["MSM_NO_ACTIVATE"] == nil {
            NSApp.activate(ignoringOtherApps: true)
        }

        // 监听主窗口关闭：开启「状态栏后台驻留」时仅隐藏 Dock 并保活后台调度器与状态栏图标。
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let closedWindow = notification.object as? NSWindow else { return }
            let isMenuBarPanel = String(describing: type(of: closedWindow)).contains("MenuBarExtra")
            guard !isMenuBarPanel else { return }
            Task { @MainActor in
                self?.handleMainWindowClosed(closedWindow)
            }
        }

        windowOpenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeMainNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                Self.sharedModel?.mainWindowVisible = true
            }
        }

        sideButtonMonitor = NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { event in
            guard event.buttonNumber == 3 || event.buttonNumber == 4 else { return event }
            guard let window = event.window, window === NSApp.keyWindow,
                  window.isMainWindow, window.attachedSheet == nil else { return event }
            Self.sideButtonHandler?(event.buttonNumber == 4)
            return nil
        }

        controlClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            let mods = event.modifierFlags.intersection([.control, .command, .option, .shift])
            let isCtrlClick = mods.contains(.control) && !mods.contains(.command) && !mods.contains(.option)
            guard Self.isDiskPageActive, isCtrlClick,
                  let window = event.window, window === NSApp.keyWindow,
                  window.isMainWindow, window.attachedSheet == nil else {
                Self.lastLeftClickHadControl = false
                return event
            }
            Self.lastLeftClickHadControl = true
            let stripped = event.modifierFlags.subtracting(.control)
            return NSEvent.mouseEvent(
                with: event.type,
                location: event.locationInWindow,
                modifierFlags: stripped,
                timestamp: event.timestamp,
                windowNumber: event.windowNumber,
                context: nil,
                eventNumber: event.eventNumber,
                clickCount: event.clickCount,
                pressure: event.pressure
            ) ?? event
        }
    }

    private func handleMainWindowClosed(_ closedWindow: NSWindow) {
        let remainingMain = NSApp.windows.contains { win in
            win !== closedWindow && win.isVisible && win.canBecomeMain
                && !String(describing: type(of: win)).contains("MenuBarExtra")
        }
        guard !remainingMain else { return }
        Self.sharedModel?.mainWindowVisible = false
        let keepAlive = Self.sharedModel?.keepRunningInMenuBar
            ?? (UserDefaults.standard.object(forKey: "keepRunningInMenuBar") as? Bool ?? true)
        if keepAlive && ProcessInfo.processInfo.environment["MSM_NO_ACTIVATE"] == nil {
            // 仅剩状态栏常驻时收起 Dock 图标；点击状态栏「打开主工作台」会自动切回 .regular。
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        let keepAlive = Self.sharedModel?.keepRunningInMenuBar
            ?? (UserDefaults.standard.object(forKey: "keepRunningInMenuBar") as? Bool ?? true)
        return !keepAlive
    }

    func applicationWillTerminate(_ notification: Notification) {
        AIAnalysisService.shutdownSharedAI()
    }
}

private struct WindowBackdropView: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            BehindWindowGlass(material: .underWindowBackground, blendingMode: .behindWindow, state: .active)
            if scheme == .dark {
                // 午夜深蓝极光氛围基底（复刻原型的深邃蓝紫通透玻璃质感，0 实时模糊开销）
                Color(red: 0.038, green: 0.052, blue: 0.098).opacity(0.84)
                RadialGradient(
                    colors: [Color(red: 0.14, green: 0.56, blue: 0.94).opacity(0.24), Color.clear],
                    center: UnitPoint(x: 0.18, y: 0.16),
                    startRadius: 20,
                    endRadius: 560
                )
                RadialGradient(
                    colors: [Color(red: 0.44, green: 0.30, blue: 0.92).opacity(0.22), Color.clear],
                    center: UnitPoint(x: 0.84, y: 0.18),
                    startRadius: 20,
                    endRadius: 540
                )
                RadialGradient(
                    colors: [Color(red: 0.06, green: 0.62, blue: 0.52).opacity(0.16), Color.clear],
                    center: UnitPoint(x: 0.52, y: 0.94),
                    startRadius: 20,
                    endRadius: 520
                )
            } else {
                Color.white.opacity(0.64)
                RadialGradient(
                    colors: [Color.blue.opacity(0.10), Color.clear],
                    center: UnitPoint(x: 0.20, y: 0.15),
                    startRadius: 20,
                    endRadius: 520
                )
                RadialGradient(
                    colors: [Color.indigo.opacity(0.08), Color.clear],
                    center: UnitPoint(x: 0.85, y: 0.20),
                    startRadius: 20,
                    endRadius: 500
                )
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: SpatialMetrics.windowInset) {
            WorkspaceSidebar()

            if let error = model.startupError {
                EmptyState(symbol: "exclamationmark.triangle", title: "无法打开本地数据库", message: error)
                    .glassSurface(cornerRadius: SpatialMetrics.panelRadius, material: .thinMaterial)
            } else {
                ZStack(alignment: .bottom) {
                    // 内容主画布（L1）：保持目录树滚动位置和展开状态，切页零缩放掉帧，响应瞬间跟手。
                    ZStack {
                        DiskView()
                            .opacity(onDisk ? 1 : 0)
                            .disabled(!onDisk)
                            .allowsHitTesting(onDisk)
                            .accessibilityHidden(!onDisk)

                        if !onDisk {
                            destination
                                .id(model.page)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .transition(.opacity)
                        }
                    }
                    .animation(.easeOut(duration: 0.14), value: model.page)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // 底部中置按需浮现的状态胶囊（L3）：不遮挡顶部标题栏与筛选条，承接扫描、AI、清理与提示信息。
                    StorageDynamicIsland()
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                        .zIndex(40)
                }
                .clipShape(RoundedRectangle(cornerRadius: SpatialMetrics.panelRadius, style: .continuous))
                .glassSurface(cornerRadius: SpatialMetrics.panelRadius, material: .ultraThinMaterial, tintOpacity: 0.025)
            }
        }
        .padding(.horizontal, SpatialMetrics.windowInset)
        .padding(.bottom, SpatialMetrics.windowInset)
        .padding(.top, 6)
        .ignoresSafeArea(.container, edges: .top)
        .background {
            WindowBackdropView()
                .ignoresSafeArea()
        }
        .background(LiquidWindowConfigurator())
        .tint(WorkspaceStyle.accent)
        .modifier(LockPrompt())
        .sheet(isPresented: Binding(
            get: { !model.editingPaths.isEmpty },
            set: { if !$0 { model.dismissRuleEditor() } }
        )) {
            CustomRuleSheet(paths: model.editingPaths) { model.dismissRuleEditor() }
        }
        .onChange(of: onDisk, initial: true) { _, active in
            AppDelegate.isDiskPageActive = active
        }
        .onAppear {
            AppDelegate.sharedModel = model
            model.startBackgroundScheduler()
            AppDelegate.sideButtonHandler = { forward in
                if forward {
                    model.goForward()
                } else {
                    model.goBack()
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshFullDiskAccess()
            model.refreshVolumeInfo()
        }
    }

    private var onDisk: Bool { model.page == .disk || model.page == .diff }

    @ViewBuilder private var destination: some View {
        switch model.page {
        case .disk, .diff: EmptyView()
        case .git: GitView()
        case .history: HistoryView()
        case .profiles: ProfilesView()
        case .cleanup: CleanupView(scope: model.cleanupScope ?? model.primaryRoot ?? "/").id(model.cleanupScope)
        case .custom: EmptyView()
        case .watch: WatchPage()
        case .cli: CLIPage()
        case .storage: StoragePage()
        case .agent: AgentPage()
        case .patrol: PatrolEditor(preferences: model.config.patrol)
        case .settings:
            VStack(spacing: 0) {
                WorkspaceHeader(.settings) {
                    Button("扫描与快照") { model.navigate(page: .storage) }
                        .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                }
                SettingsView()
            }
        }
    }
}
