import AppKit
import MSMCore
import SwiftUI

enum SettingsTab: String, CaseIterable {
    case general = "常规"
    case scan = "扫描范围"
    case ai = "AI 分析"
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("settingsTab") private var tab = SettingsTab.general
    @AppStorage("showLocalAnalysisBanner") private var showLocalAnalysisBanner = true
    @AppStorage("showMenuBarFreeSpace") private var showMenuBarFreeSpace = true
    @State private var launchAtLogin = LaunchAtLoginManager.isEnabled
    @State private var loginError: String?
    @State private var skippedPrivacyPaths: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            GlassSegmentedControl(
                selection: $tab,
                items: SettingsTab.allCases.map { .init(value: $0, title: $0.rawValue) }
            )
            .padding(.vertical, 12)

            switch tab {
            case .general: general
            case .scan: scanSettings
            case .ai: AgentSettingsView()
            }
        }
        .onChange(of: model.settingsFocus, initial: true) { previous, focus in
            switch focus {
            case .permission:
                tab = .general
            case .ai:
                tab = .ai
                model.settingsFocus = nil
            case nil:
                // 仅用于首次进入时的截图，消费完焦点后不覆盖刚选中的标签。
                guard previous == nil else { return }
                #if DEBUG
                switch ProcessInfo.processInfo.environment["MSM_SETTINGS_TAB"] {
                case "ai": tab = .ai
                case "scan": tab = .scan
                default: break
                }
                #endif
            }
        }
    }

    private var general: some View {
        @Bindable var model = model
        return ScrollViewReader { proxy in
            Form {
                Section("状态栏监控与后台服务") {
                    Toggle("关闭主窗口后在状态栏后台驻留", isOn: $model.keepRunningInMenuBar)
                    Toggle("状态栏显示可用空间数字", isOn: $showMenuBarFreeSpace)
                    Toggle("登录 macOS 时自动启动", isOn: Binding(
                        get: { launchAtLogin },
                        set: { enabled in
                            loginError = LaunchAtLoginManager.setEnabled(enabled)
                            launchAtLogin = LaunchAtLoginManager.isEnabled
                        }
                    ))
                    if let loginError {
                        Text("无法更新登录项：\(loginError)").font(.callout).foregroundStyle(.orange)
                    }
                    Text("开启驻留后，点击窗口红色关闭按钮不会退出应用，顶部状态栏会持续监控磁盘可用空间并按计划执行「\(model.config.patrol.scheduleLabel)」。如需彻底退出，请在状态栏菜单点击「完全退出」或按 ⌘Q。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("快照与缓存") {
                    SnapshotStorageView(detailed: false)
                }
                Section("界面") {
                    Toggle("在磁盘页顶部显示本地分析横幅", isOn: $showLocalAnalysisBanner)
                    Text("关闭后仍可从左侧「巡检 Agent」查看整盘分析。存在待校准缺口或缺少可比快照时会自动隐藏。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("权限") {
                    permission
                        .id(SettingsFocus.permission)
                }
                Section("清理") {
                    Picker("普通文件", selection: binding(\.deletionMode)) {
                        ForEach(DeletionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Text(model.config.deletionMode == .trash
                         ? "清空废纸篓后才会释放空间，清空前可以恢复。"
                         : "直接删除后无法从废纸篓恢复。")
                        .font(.callout).foregroundStyle(.secondary)
                    LockSettings()
                }
                UpdateSettings()
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .task(id: model.settingsFocus) {
                guard model.settingsFocus == .permission else { return }
                await Task.yield()
                withAnimation { proxy.scrollTo(SettingsFocus.permission, anchor: .center) }
                try? await Task.sleep(for: .seconds(2.5))
                if !Task.isCancelled, model.settingsFocus == .permission { model.settingsFocus = nil }
            }
            .task(id: model.lastOutcome?.session?.id) { await loadSkippedPrivacyPaths() }
            .onDisappear {
                if model.settingsFocus == .permission { model.settingsFocus = nil }
            }
        }
    }

    private var permission: some View {
        let granted = model.hasFullDiskAccess
        let focused = model.settingsFocus == .permission
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(granted ? "已授予完全磁盘访问权限" : "未授予完全磁盘访问权限",
                      systemImage: granted ? "checkmark.shield" : "exclamationmark.shield")
                    .foregroundStyle(granted ? WorkspaceStyle.accent : Color.orange)
                Spacer()
                Button("打开系统设置") { model.openFullDiskAccessSettings() }
                if !granted || !skippedPrivacyPaths.isEmpty {
                    Button(granted ? "全量重扫" : "授权后重扫") { rescanWithFullAccess() }
                        .disabled(model.isScanning || model.isCleaning)
                }
            }
            if !granted {
                Text("授权后请全量重扫，补上之前跳过的隐私目录。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !skippedPrivacyPaths.isEmpty {
                DisclosureGroup("上次跳过的隐私目录（\(skippedPrivacyPaths.count)）") {
                    ForEach(skippedPrivacyPaths, id: \.self) { path in
                        Text(PathUtil.display(path)).font(.callout.monospaced())
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
                    }
                }
            }
        }
        .padding(8)
        .background(WorkspaceStyle.accent.opacity(focused ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(WorkspaceStyle.accent.opacity(focused ? 1 : 0), lineWidth: 2))
    }

    private var scanSettings: some View {
        Form {
            Section("扫描哪些文件夹") {
                PathListEditor(title: "扫描起点", hint: "默认从第一项开始扫描，/ 代表整个启动盘。添加多个目录不会依次扫描。",
                               paths: binding(\.scanRoots), ordered: true)
                PathListEditor(title: "始终跳过", hint: "扫描时略过这些文件夹和所有子目录。",
                               paths: binding(\.skipPaths))
                PathListEditor(title: "未授权时跳过", hint: "没有完全磁盘访问权限时，跳过这些隐私目录，减少系统弹窗。",
                               paths: binding(\.privacySkipPaths))
            }
            Section("快照里记录什么") {
                PathListEditor(title: "也记录小文件", hint: "默认单独记录 ≥ 1 MB 的文件。在扫描范围内选定文件夹，就能追踪里面的小文件。只存路径和大小等信息，不存内容。",
                               paths: binding(\.fullIndexPaths))
                Text("更改跳过或小文件设置后，下次扫描会重建缓存。记录的文件越多，快照占用越大。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("Git 盘点") {
                PathListEditor(title: "额外的 Git 仓库", hint: "补充扫描缓存里没有的仓库。请选择直接包含 .git/HEAD 的仓库根目录，不会搜索子目录。添加后去 Git 页重新盘点，磁盘扫描范围不变。",
                               paths: binding(\.gitSearchRoots))
            }
            Section {
                DisclosureGroup("高级设置") {
                    threshold("深层目录最小占用", hint: "从第 3 层起，只记录达到这个大小的目录。完整记录小文件的目录除外。",
                              key: \.snapshotMinBytes, range: 1...1000, step: 5)
                    threshold("报告中的最小变化", hint: "目录增减达到这个大小时，报告才会列出变化原因。",
                              key: \.reportMinDeltaBytes, range: 10...10_000, step: 50)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func threshold(_ title: String, hint: String, key: WritableKeyPath<AppConfig, Int64>,
                           range: ClosedRange<Int>, step: Int) -> some View {
        let bytes = binding(key)
        let mb = Binding(get: { Int(bytes.wrappedValue / 1_000_000) },
                         set: { bytes.wrappedValue = Int64($0) * 1_000_000 })
        return Stepper(value: mb, in: range, step: step) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(title) · \(Format.bytes(bytes.wrappedValue))").monospacedDigit()
                Text(hint).font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func loadSkippedPrivacyPaths() async {
        let privacy = Set(model.config.privacySkipPaths.map(PathUtil.normalize))
        guard !privacy.isEmpty, let reader = model.reader else {
            skippedPrivacyPaths = []
            return
        }
        let paths = await Task.detached {
            let skipped = ((try? reader.flaggedNodes(.skipped)) ?? []).map(\.path)
            return skipped.filter { path in
                guard path != "/System/Volumes", privacy.contains(path) else { return false }
                return !privacy.contains { ancestor in
                    ancestor != path && PathUtil.isAncestor(ancestor, of: path)
                }
            }.sorted()
        }.value
        if !Task.isCancelled { skippedPrivacyPaths = paths }
    }

    private func rescanWithFullAccess() {
        model.refreshFullDiskAccess()
        guard model.hasFullDiskAccess else {
            model.openFullDiskAccessSettings()
            return
        }
        model.settingsFocus = nil
        model.scan(full: true)
        model.navigate(page: .disk)
    }

    private func binding<T>(_ key: WritableKeyPath<AppConfig, T>) -> Binding<T> {
        Binding(get: { model.config[keyPath: key] },
                set: { value in model.updateConfig { $0[keyPath: key] = value } })
    }
}

private struct PathListEditor: View {
    let title: String
    let hint: String
    @Binding var paths: [String]
    var allowsFiles = false
    var ordered = false

    var body: some View {
        DisclosureGroup {
            ForEach(paths, id: \.self) { path in
                HStack {
                    Text(verbatim: path).font(.callout.monospaced()).lineLimit(1)
                        .truncationMode(.middle).textSelection(.enabled).help(path)
                    Spacer()
                    if ordered && path != paths.first {
                        Button("设为首选") { paths = [path] + paths.filter { $0 != path } }
                    }
                    Button { paths.removeAll { $0 == path } } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless).help("移除 \(path)")
                }
            }
            Button(action: add) { Label(allowsFiles ? "添加项目…" : "添加文件夹…", systemImage: "plus") }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(title)
                    Spacer()
                    Text(ordered ? paths.first ?? "未设置" : "\(paths.count) 项")
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = allowsFiles
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        var known = Set(paths.map(PathUtil.normalize))
        let added = panel.urls.map { PathUtil.display($0.path) }.filter { known.insert(PathUtil.normalize($0)).inserted }
        if !added.isEmpty { paths.append(contentsOf: added) }
    }
}
