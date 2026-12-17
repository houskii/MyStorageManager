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
                .frame(minWidth: 1000, minHeight: 640)
        }
        .defaultSize(width: 1320, height: 860)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {}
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
    private var sideButtonMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // swift run 启动时没有 bundle，需要手动设成常规 App 才会出现在 Dock 并拿到焦点。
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
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        AIAnalysisService.shutdownSharedAI()
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            topbar
            Divider()
            Group {
                if let error = model.startupError {
                    EmptyState(symbol: "exclamationmark.triangle", title: "无法打开本地数据库", message: error)
                } else {
                    switch model.page {
                    case .disk: DiskView()
                    case .diff: SnapshotDiffView()
                    case .git: GitView()
                    case .history: HistoryView()
                    case .settings: SettingsView()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .sheet(item: Binding(get: { model.cleanupScope.map(ScopeBox.init) }, set: { model.cleanupScope = $0?.scope })) { box in
            CleanupView(scope: box.scope)
                .frame(minWidth: 860, idealWidth: 980, minHeight: 600, idealHeight: 760)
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
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // 用户可能刚在系统设置里勾完权限：回到前台立刻更新状态，不用等下一次扫描。
            model.refreshFullDiskAccess()
        }
    }

    private var topbar: some View {
        HStack(spacing: 16) {
            Picker("页面", selection: Binding(
                get: { model.page },
                set: { model.page = $0 }
            )) {
                ForEach(Page.allCases) { page in
                    Text(page.title).tag(page)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                DiskBar(volume: model.volume)
                    .frame(width: 120, height: 6)
                Text("可用 \(Format.bytes(model.volume.free)) / \(Format.bytes(model.volume.total))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

struct ScopeBox: Identifiable {
    var scope: String
    var id: String { scope }
}
