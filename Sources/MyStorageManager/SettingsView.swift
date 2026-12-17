import AppKit
import MSMCore
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var config = AppConfig()
    @State private var argumentsText = ""
    @State private var acpArgumentsText = ""
    @State private var testing = false
    @State private var testStatus: String?
    @State private var testFailed = false
    /// 缓存里因为没有权限被跳过的隐私目录；查询在后台做，不在 body 里查数据库。
    @State private var skippedPrivacyPaths: [String] = []

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                UpdateSettings()
                Section("AI 分析") {
                Picker("后端", selection: binding(\.ai.backend)) {
                    ForEach(AIConfig.Backend.allCases, id: \.self) { backend in
                        Text(backend.title).tag(backend)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()

                if config.ai.backend == .command {
                    TextField("命令", text: binding(\.ai.command))
                    TextField("参数", text: $argumentsText)
                        .onChange(of: argumentsText) { _, value in
                            update { $0.ai.arguments = value.split(whereSeparator: \.isWhitespace).map(String.init) }
                        }
                } else if config.ai.backend == .acp {
                    TextField("命令", text: binding(\.ai.acpCommand))
                    TextField("参数", text: $acpArgumentsText)
                        .onChange(of: acpArgumentsText) { _, value in
                            update { $0.ai.acpArguments = value.split(whereSeparator: \.isWhitespace).map(String.init) }
                        }
                    TextField("模型", text: binding(\.ai.acpModel))
                    HStack(spacing: 8) {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let status = model.aiStatus
                            Text(status.isRunning ? "运行中 pid \(status.pid ?? 0)" : "未启动")
                                .font(.caption)
                                .foregroundStyle(status.isRunning ? Color.indigo : Color.secondary)
                                .monospacedDigit()
                        }
                        Button("重启") { model.restartAI() }
                    }
                } else {
                    TextField("Base URL", text: binding(\.ai.baseURL))
                    TextField("模型", text: binding(\.ai.model))
                    SecureField("API Key", text: binding(\.ai.apiKey))
                    TextField("API Key 环境变量", text: binding(\.ai.apiKeyEnv))
                }

                Stepper(value: binding(\.ai.timeoutSeconds), in: 30...1800, step: 30) {
                    Text("超时 \(config.ai.timeoutSeconds) 秒")
                }

                HStack(spacing: 8) {
                    Button("恢复默认（常驻 dsh + DeepSeek Flash）") {
                        config.ai = AIConfig()
                        argumentsText = AIConfig().arguments.joined(separator: " ")
                        acpArgumentsText = AIConfig().acpArguments.joined(separator: " ")
                        update { $0.ai = AIConfig() }
                        testStatus = nil
                    }
                    Button("测试") { Task { await runTest() } }
                        .disabled(testing)
                    if testing { ProgressView().controlSize(.small) }
                }
                if let testStatus {
                    Text(testStatus)
                        .font(.caption)
                        .foregroundStyle(testFailed ? Color.red : Color.indigo)
                        .fixedSize(horizontal: false, vertical: true)
                }

                }

                Section("权限") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(model.hasFullDiskAccess ? "已授予完全磁盘访问权限" : "未授予完全磁盘访问权限", systemImage: model.hasFullDiskAccess ? "checkmark.shield" : "exclamationmark.shield")
                                .foregroundStyle(model.hasFullDiskAccess ? .indigo : .orange)
                            Spacer()
                            // 授权回到 App 后状态会自动变成已授权，但缓存里那些目录还没扫：仍然给出重扫入口。
                            if !model.hasFullDiskAccess || !skippedPrivacyPaths.isEmpty {
                                Button(model.hasFullDiskAccess ? "全量重扫" : "已授权，全量重扫") { rescanWithFullAccess() }
                                    .disabled(model.isScanning)
                            }
                            Button("打开系统设置") { model.openFullDiskAccessSettings() }
                        }
                        if !skippedPrivacyPaths.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(skippedPrivacyPaths, id: \.self) { path in
                                    Text(PathUtil.display(path))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                    }
                    .padding(8)
                    .background(
                        permissionHighlighted ? Color.accentColor.opacity(0.12) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(permissionHighlighted ? Color.accentColor : Color.clear, lineWidth: 2)
                    )
                    .id(SettingsFocus.permission)
                }

                Section("清理方式") {
                Picker("普通文件清理方式", selection: binding(\.deletionMode)) {
                    ForEach(DeletionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                Text("移入废纸篓可恢复，清空前不释放空间。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Section("扫描") {
                PathListEditor(title: "扫描根目录", paths: binding(\.scanRoots), chooseDirectories: true)
                PathListEditor(title: "完整索引的目录（含小文件）", paths: binding(\.fullIndexPaths), chooseDirectories: true)
                Text("只选择需要追踪小文件的目录。变更收录范围后需要重建缓存，快照占用会增加。").font(.callout).foregroundStyle(.secondary)
                PathListEditor(title: "额外跳过的目录", paths: binding(\.skipPaths), chooseDirectories: true)
                PathListEditor(title: "无完全磁盘访问权限时跳过的隐私目录", paths: binding(\.privacySkipPaths), chooseDirectories: true)
                Stepper(value: Binding(get: { Int(config.snapshotMinBytes / 1_000_000) }, set: { value in update { $0.snapshotMinBytes = Int64(value) * 1_000_000 } }), in: 1...1000, step: 5) {
                    Text("快照记录的最小目录：\(config.snapshotMinBytes / 1_000_000) MB")
                }
                Stepper(value: Binding(get: { Int(config.reportMinDeltaBytes / 1_000_000) }, set: { value in update { $0.reportMinDeltaBytes = Int64(value) * 1_000_000 } }), in: 10...10_000, step: 50) {
                    Text("增长归因的最小变化：\(config.reportMinDeltaBytes / 1_000_000) MB")
                }
                }

                Section("清理保护") {
                PathListEditor(title: "命中即不清理的路径（含子目录）", paths: binding(\.protectedPaths), chooseDirectories: false)
                }

                Section("Git") {
                PathListEditor(title: "额外的仓库路径（扫描缓存之外）", paths: binding(\.gitSearchRoots), chooseDirectories: true)
                }

                Section("数据") {
                Button("查看快照与缓存占用") { model.navigate(page: .storage) }
                LabeledContent("本地数据目录") {
                    HStack {
                        Text(PathUtil.display(model.engine?.paths.root ?? "-"))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("显示") { model.reveal(model.engine?.paths.root ?? PathUtil.home) }
                    }
                }
                LabeledContent("LumaSweeper 清理记录") {
                    Button("导入") { model.importLuma() }
                }
                }
            }
            .formStyle(.grouped)
            .onAppear {
                config = model.config
                argumentsText = config.ai.arguments.joined(separator: " ")
                acpArgumentsText = config.ai.acpArguments.joined(separator: " ")
                scrollToFocus(proxy)
            }
            .onChange(of: model.settingsFocus) { _, _ in scrollToFocus(proxy) }
            .task(id: model.lastOutcome?.session?.id ?? 0) { await loadSkippedPrivacyPaths() }
        }
    }

    private var permissionHighlighted: Bool {
        model.settingsFocus == .permission
    }

    /// 从磁盘页点「未授权跳过」过来：滚到权限区、高亮约 2.5 秒，写法与 Git 页的定位一致。
    private func scrollToFocus(_ proxy: ScrollViewProxy) {
        guard model.settingsFocus == .permission else { return }
        withAnimation { proxy.scrollTo(SettingsFocus.permission, anchor: .center) }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if model.settingsFocus == .permission { model.settingsFocus = nil }
        }
    }

    /// 当前扫描缓存里确实因为权限被跳过的隐私目录，只列顶层且不含 /System/Volumes。
    private func loadSkippedPrivacyPaths() async {
        let privacy = Set(model.config.privacySkipPaths.map(PathUtil.normalize))
        guard !privacy.isEmpty, let reader = model.reader else {
            skippedPrivacyPaths = []
            return
        }
        skippedPrivacyPaths = await Task.detached {
            let skipped = ((try? reader.flaggedNodes(.skipped)) ?? []).map(\.path)
            return skipped.filter { path in
                guard path != "/System/Volumes", privacy.contains(path) else { return false }
                return !privacy.contains { ancestor in
                    ancestor != path && PathUtil.isAncestor(ancestor, of: path)
                }
            }
            .sorted()
        }.value
    }

    private func rescanWithFullAccess() {
        model.refreshFullDiskAccess()
        model.settingsFocus = nil
        model.scan(full: true)
        model.navigate(page: .disk)
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AppConfig, T>) -> Binding<T> {
        Binding(get: { config[keyPath: keyPath] }, set: { value in update { $0[keyPath: keyPath] = value } })
    }

    private func update(_ change: (inout AppConfig) -> Void) {
        let previous = config
        change(&config)
        // onAppear 给参数输入框赋值也会触发 onChange；配置没变就不要写文件。
        guard config != previous, config != model.config else { return }
        model.updateConfig(change)
    }

    private func runTest() async {
        guard let engine = model.engine else {
            testStatus = "没有可用的引擎"
            testFailed = true
            return
        }
        testing = true
        testStatus = nil
        testFailed = false
        do {
            let result = try await engine.ai.test()
            testStatus = "成功，用时 \(String(format: "%.1f", result.seconds)) 秒：\(String(result.reply.prefix(60)))"
            testFailed = false
        } catch {
            testStatus = error.localizedDescription
            testFailed = true
        }
        testing = false
    }
}

private struct PathListEditor: View {
    var title: String
    @Binding var paths: [String]
    var chooseDirectories: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Button {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = !chooseDirectories
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK {
                        let added = panel.urls.map { PathUtil.display($0.path) }.filter { !paths.contains($0) }
                        paths.append(contentsOf: added)
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
            }
            if paths.isEmpty {
                Text("无").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(paths, id: \.self) { path in
                HStack {
                    Text(path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button {
                        paths.removeAll { $0 == path }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
    }
}
