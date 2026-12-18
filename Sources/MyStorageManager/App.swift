import AppKit
import Combine
import MSMCore
import SwiftUI

@main
struct MyStorageManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("MyStorageManager") {
            RootView()
                .environment(model)
                .frame(minWidth: 1080, minHeight: 650)
        }
        .defaultSize(width: 1420, height: 870)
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
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 鼠标侧键由当前窗口的 RootView 接管：true 为前进。
    static var sideButtonHandler: ((Bool) -> Void)?
    /// 磁盘页激活时把 Ctrl+左键 当作多选切换（避免被 .contextMenu 劫持；真右键 .rightMouseDown 不受影响）。
    static var isDiskPageActive = false
    static var lastLeftClickHadControl = false
    private var sideButtonMonitor: Any?
    private var controlClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // swift run 启动时没有 bundle，需要手动设成常规 App 才会出现在 Dock 并拿到焦点。
        _ = Updates.shared
        NSApp.setActivationPolicy(.regular)
        // 开发截图时用 MSM_APPEARANCE=light / dark 固定外观，检查深浅色下的对比度。
        switch ProcessInfo.processInfo.environment["MSM_APPEARANCE"] {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        // 开发截图时设置 MSM_NO_ACTIVATE，避免抢走正在用的窗口的键盘焦点。
        if ProcessInfo.processInfo.environment["MSM_NO_ACTIVATE"] == nil {
            NSApp.activate(ignoringOtherApps: true)
        }
        // 鼠标侧键：3 后退、4 前进，和 Finder 一致；只在主窗口是 key window 且没有 sheet 时生效。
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

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        AIAnalysisService.shutdownSharedAI()
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            WorkspaceSidebar()
            Divider()
            if let error = model.startupError {
                EmptyState(symbol: "exclamationmark.triangle", title: "无法打开本地数据库", message: error)
            } else {
                ZStack {
                    // 保留树的滚动位置和展开状态。其他页面按需加载，避免隐藏的表单覆盖新设置。
                    DiskView()
                        .opacity(onDisk ? 1 : 0)
                        .disabled(!onDisk).allowsHitTesting(onDisk).accessibilityHidden(!onDisk)
                    if !onDisk {
                        destination.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(WorkspaceStyle.canvas)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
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
            AppDelegate.sideButtonHandler = { forward in
                if forward {
                    model.goForward()
                } else {
                    model.goBack()
                }
            }
        }
        .task {
            while !Task.isCancelled {
                model.checkSchedule()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 用户可能刚在系统设置里勾完权限：回到前台立刻更新状态，不用等下一次扫描。
            model.refreshFullDiskAccess()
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
                WorkspaceHeader(.settings) { Button("扫描与快照") { model.navigate(page: .storage) } }
                SettingsView()
            }
        }
    }
}
