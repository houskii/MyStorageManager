import SwiftUI
import MSMCore

struct AgentSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var draft = AIConfig()
    @State private var drafts = [String: AIConfig]()
    @State private var recent = [AgentKind: AIConfig]()
    @State private var installed = [AgentKind: String]()
    @State private var scanning = false
    @State private var manualModel = false
    @State private var advanced = false
    @State private var busy = false
    @State private var message = ""
    @State private var failed = false
    @State private var models = [String]()
    @State private var efforts = [String]()
    @State private var byModel = [String:[String]]()

    private var kind: AgentKind { draft.kind }
    private var active: AIConfig { model.config.ai }
    private var preferred: AgentKind? { AgentDiscovery.recommend(installed, current: active) }
    private var api: Bool { draft.backend == .openAI }
    private var command: Bool { draft.backend == .command }
    private var options: [String] { models.isEmpty ? draft.modelChoices : models }
    private var levels: [String] {
        byModel[draft.selectedModel] ?? (efforts.isEmpty ? draft.effortChoices : efforts)
    }
    private var canRead: Bool {
        !api && (!command || [.trae, .codex, .agy].contains(kind))
    }
    private var changed: Bool { draft != editable(active) }

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 16) {
                sidebar.frame(width: 232)
                VStack(spacing: 14) {
                    WorkspaceCard("") {
                        HStack {
                            AgentIcon(kind: kind)
                            Text(kind.title).font(.title2.bold())
                            Spacer()
                            Button("恢复预设") { load(preset(kind, draft.backend, draft.api)) }
                                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                            Button(changed ? "保存并使用" : "使用中", action: save)
                                .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                                .disabled(!changed)
                        }
                        Divider().opacity(0.45)
                        line("接入方式") {
                            GlassSegmentedControl(
                                selection: Binding(get: { draft.backend }, set: { choose(preset(kind, $0)) }),
                                items: kind.backends.map { .init(value: $0, title: $0.title) }
                            )
                        }
                        if api { apiFields } else { localFields }
                        Divider()
                        inference
                        advancedFields
                        Divider()
                        HStack {
                            Button("测试连接") { contact(read: false) }
                            if busy { ProgressView().controlSize(.small) }
                            Text("仅发送「请回复 OK」，可能消耗额度。").foregroundStyle(.secondary).font(.callout)
                            Spacer()
                            if !changed && draft.backend == .acp {
                                Button(model.aiStatus.isRunning ? "重启连接" : "启动连接") { model.restartAI() }
                            }
                        }
                        if !message.isEmpty {
                            Text(verbatim: message).foregroundStyle(failed ? Color.orange : WorkspaceStyle.accent)
                                .textSelection(.enabled).lineLimit(5)
                        }
                    }
                }
            }
            .disabled(busy)
            .frame(maxWidth: 1120).padding(.horizontal, 24).padding(.bottom, 24)
        }
        .onChange(of: draft) { _, _ in message = "" }
        .onChange(of: draft.executable) { _, _ in models = []; efforts = []; byModel = [:] }
        .onChange(of: draft.launchArguments) { _, _ in models = []; efforts = []; byModel = [:] }
        .onAppear {
            for config in model.config.savedAgents.values.sorted(by: { $0.profileKey < $1.profileKey }) {
                recent[config.kind] = editable(config)
            }
            load(editable(active))
            scan()
        }
    }

    private var sidebar: some View {
        WorkspaceCard("") {
            HStack {
                Text("本机 Agent").font(.title3.bold())
                Spacer()
                Button(action: scan) { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).disabled(scanning).help("重新查找")
            }
            VStack(spacing: 4) {
                ForEach([true, false], id: \.self) { found in
                    ForEach(AgentKind.allCases.filter { (installed[$0] != nil) == found }) { item in
                        Button {
                            if kind != item { choose(recent[item] ?? preset(item)) }
                        } label: {
                            HStack(spacing: 8) {
                                AgentIcon(kind: item).opacity(found || item == .custom ? 1 : 0.55)
                                Text(item.title).lineLimit(1)
                                Spacer(minLength: 0)
                                if item == preferred {
                                    Text("推荐").font(.caption.bold()).foregroundStyle(WorkspaceStyle.accent)
                                } else if !found && item != .custom {
                                    Text("未找到").font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.horizontal, 9).frame(height: 36)
                            .background(WorkspaceStyle.accent.opacity(kind == item ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(installed[item] ?? item.title)
                    }
                }
            }
            Divider()
            Text("当前使用 · \(active.kind.title)").bold()
            Text(scanning ? "正在查找…" : "找到 \(installed.count) 个工具。只检查安装路径，不读取登录信息。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func line<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).frame(width: 82, alignment: .leading)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var localFields: some View {
        line("程序路径") {
            TextField("命令名或完整路径", text: $draft.executable).textFieldStyle(.roundedBorder)
        }
        if let path = installed[kind], path != draft.executable {
            line("本机找到") {
                HStack {
                    Text(verbatim: path).font(.callout).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Button("使用此路径") { draft.executable = path }.buttonStyle(.link)
                }
            }
        }
        Text(command ? "使用本机工具的登录和配置，通过标准输入发送提示词。" :
                "使用本机工具的会话协议。读取模型只查询选项，不发送磁盘数据。")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var apiFields: some View {
        line("请求协议") {
            Picker("", selection: Binding(get: { draft.api }, set: { choose(preset(kind, .openAI, $0)) })) {
                ForEach(AgentAPI.allCases, id: \.self) { Text($0.title).tag($0) }
            }.labelsHidden()
        }
        line("服务地址") {
            TextField("填写基础地址，程序会补全请求路径", text: Binding(get: { draft.baseURL }, set: { address in
                if address != draft.baseURL {
                    draft.baseURL = address
                    draft.apiKey = ""
                    draft.apiKeyEnv = ""
                }
            }))
        }
        line("密钥变量") { TextField("环境变量名", text: $draft.apiKeyEnv) }
        line("API Key") { SecureField("可选，留空时从环境变量读取", text: $draft.apiKey) }
        Text("直接填写的密钥会明文保存在本机配置中。修改地址会清空密钥和变量名。")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var inference: some View {
        if command && kind == .dsh {
            Text("dsh 命令行沿用本机配置。切换到 Agent 协议可读取并选择模型。")
                .font(.callout).foregroundStyle(.secondary)
        } else {
            line("模型") {
                HStack {
                    choice(api ? "模型 ID" : "跟随 Agent", value: Binding(get: { draft.selectedModel }, set: {
                        draft.selectedModel = $0
                        draft.effort = ""
                    }), options: options, allowDefault: !api)
                    if canRead { Button("读取模型") { contact(read: true) } }
                }
            }
            line("思考强度") {
                choice("默认 · effort", value: $draft.effort, options: levels, allowDefault: true)
            }
        }
    }

    private func choice(_ placeholder: String, value: Binding<String>, options: [String], allowDefault: Bool) -> some View {
        HStack {
            if kind == .dsh, !api, !manualModel, let label = dshLabel(value.wrappedValue) {
                Text(label).frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                    .help(value.wrappedValue)
                Button("编辑") { manualModel = true }.buttonStyle(.link)
            } else {
                TextField(placeholder, text: value)
            }
            Menu("选择") {
                if allowDefault { Button("使用默认") { value.wrappedValue = "" } }
                ForEach(options, id: \.self) { option in
                    Button(dshLabel(option) ?? option) { value.wrappedValue = option; manualModel = false }
                }
            }.frame(width: 76).disabled(options.isEmpty && !allowDefault)
        }
    }

    private func dshLabel(_ id: String) -> String? {
        guard kind == .dsh, !api, id.hasPrefix("["),
              let parts = try? JSONDecoder().decode([String].self, from: Data(id.utf8)), parts.count == 2 else { return nil }
        return id == AIConfig().acpModel ? "DeepSeek Flash · 官方" : parts.reversed().joined(separator: " · ")
    }

    private var advancedFields: some View {
        DisclosureGroup(api ? "请求超时" : "启动参数与超时", isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 8) {
                line("超时") { Stepper("\(draft.timeoutSeconds) 秒", value: $draft.timeoutSeconds, in: 10...3600, step: 10) }
                if !api {
                    Text(command ? "每行一个参数。模型与强度会自动追加，自定义命令可用 {model} 和 {effort} 指定位置。" : "每行一个启动参数。模型与强度通过会话协议传递。")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(draft.launchArguments.indices, id: \.self) { index in
                        HStack {
                            TextField("空字符串", text: Binding(get: {
                                draft.launchArguments.indices.contains(index) ? draft.launchArguments[index] : ""
                            }, set: { if draft.launchArguments.indices.contains(index) { draft.launchArguments[index] = $0 } }))
                            Button { draft.launchArguments.remove(at: index) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.plain)
                        }
                    }
                    Button("添加参数") { draft.launchArguments.append("") }
                }
            }.padding(.top, 10)
        }
    }

    private func scan() {
        scanning = true
        Task {
            installed = await Task.detached(priority: .utility) { AgentDiscovery.find() }.value
            scanning = false
        }
    }

    private func preset(_ item: AgentKind, _ backend: AIConfig.Backend? = nil, _ api: AgentAPI? = nil) -> AIConfig {
        item.preset(path: installed[item], backend: backend, api: api)
    }

    private func editable(_ config: AIConfig) -> AIConfig {
        var result = config
        if config.agent == nil && config.backend == .command { result.model = "" }
        result.agent = config.kind
        return result
    }

    private func choose(_ target: AIConfig) {
        drafts[draft.profileKey] = draft
        recent[kind] = draft
        let key = target.profileKey
        let stored = active.profileKey == key ? active : model.config.savedAgents[key]
        load(drafts[key] ?? stored.map(editable) ?? target)
    }

    private func load(_ target: AIConfig) {
        draft = target
        manualModel = false
        message = ""
        advanced = false
        models = []
        efforts = []
        byModel = [:]
    }

    private func save() {
        do {
            if api {
                guard !draft.model.isEmpty, !draft.baseURL.isEmpty else { throw MSMError("请填写服务地址和模型") }
                try AgentHTTP.validateProfile(draft)
            } else {
                guard !draft.executable.isEmpty else { throw MSMError("请填写程序路径") }
                if command { _ = try draft.commandArguments() }
            }
            let automatic = model.config.patrol.autoAI
            model.updateConfig { $0.selectAgent(draft) }
            guard active == draft else { throw MSMError("保存失败，请检查本地配置文件权限") }
            message = automatic && !model.config.patrol.autoAI ? "已保存。接入方式已变更，自动发送已暂停，可在巡检偏好中重新开启。" : "已保存，下一次分析生效。"
            failed = false
        } catch { failed = true; message = error.localizedDescription }
    }

    private func contact(read: Bool) {
        guard let engine = model.engine else { return }
        busy = true
        message = ""
        var config = draft
        if read && command {
            config = kind.preset(path: draft.executable, backend: kind == .codex ? .codexRPC : .acp)
        }
        let client = AIClient(config: config, workDirectory: engine.paths.aiWorkDirectory)
        Task {
            defer { busy = false }
            do {
                if read {
                    let choices = try await client.choices()
                    models = choices.models
                    efforts = choices.efforts
                    byModel = choices.byModel
                    message = models.isEmpty ? "工具没有提供模型列表，可手动输入或使用默认值。" : "读取到 \(models.count) 个模型，可在「选择」中切换。"
                } else {
                    _ = try await client.complete("请回复 OK")
                    message = "连接成功，已收到回答。"
                }
                failed = false
            } catch { failed = true; message = error.localizedDescription }
        }
    }
}
