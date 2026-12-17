import MSMCore
import SwiftUI

struct AgentPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.agent) {
                Button("配置 Agent") {
                    model.navigate(page: .settings)
                    model.settingsFocus = .ai
                }
                Button("编辑偏好") { model.navigate(page: .patrol) }
                Button("选择开发类型") { model.navigate(page: .profiles) }.buttonStyle(.borderedProminent)
            }
            ScrollView {
                if let advice = model.advice {
                    HStack(alignment: .top, spacing: 18) {
                        VStack(spacing: 16) {
                            WorkspaceCard("本地分析") {
                                Text(advice.summary).lineSpacing(4)
                                if !model.patrolText.isEmpty {
                                    Divider()
                                    Text(verbatim: model.patrolText).textSelection(.enabled).lineSpacing(4)
                                }
                                if let error = model.patrolError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                                Button(model.patrolBusy ? "分析中…" : "发送摘要给 " + model.config.ai.backendTitle) {
                                    model.askAgent()
                                }.disabled(model.patrolBusy)
                                Text("仅发送编号、常见目录类别、容量变化、清理统计和你填写的偏好。可在右侧预览提示词。")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            WorkspaceCard("清理习惯") {
                                if let run = advice.runID {
                                    Text("最近一次清理 #\(run)")
                                } else { Text("还没有已结束的清理。").foregroundStyle(.secondary) }
                                ForEach(advice.evidence.filter { $0.count != nil }.sorted { ($0.count ?? 0) > ($1.count ?? 0) }.prefix(5)) { row in
                                    item(row, reason: false)
                                }
                                Button("全部记录") { model.navigate(page: .history) }
                            }
                        }
                        VStack(spacing: 16) {
                            WorkspaceCard("值得查看") {
                                if advice.suggestions.isEmpty { Text("没有符合条件的记录").foregroundStyle(.secondary) }
                                ForEach(advice.suggestions) { item($0, reason: true) }
                                Text("建议仅供查看。所有清理均需手动确认。").foregroundStyle(.secondary)
                            }
                            WorkspaceCard("分析依据") {
                                ForEach(advice.queries.indices, id: \.self) { i in
                                    DisclosureGroup(CLIPage.display(advice.queries[i])) {
                                        output(advice.outputs[i])
                                    }.font(.callout.monospaced())
                                }
                                DisclosureGroup("预览完整提示词") { output(advice.prompt) }
                            }
                        }
                    }.padding(22)
                } else {
                    ContentUnavailableView {
                        Label(model.latestSession == nil ? "需要一份快照" : "整盘分析", systemImage: "sparkles")
                    } description: { Text(model.patrolError ?? (model.latestSession == nil ? "完成首次扫描后自动分析。" : "正在汇总快照…")) }
                    actions: { Button("返回磁盘") { model.navigate(page: .disk) } }
                    .padding(.top, 80)
                }
            }
        }
    }

    private func output(_ value: String) -> some View {
        ScrollView {
            Text(verbatim: value).font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(height: 230)
    }

    private func item(_ row: DiskAdvice.Evidence, reason: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: PathUtil.display(row.path)).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(row.path)
                Spacer()
                Button("定位") { model.reveal(inDisk: row.path) }
            }
            Text(row.basis).font(.callout).foregroundStyle(.secondary)
            if reason { Text(row.suggestion).font(.callout) }
        }
    }
}

struct PatrolEditor: View {
    @Environment(AppModel.self) private var model
    @State var preferences: PatrolPreferences
    @State private var hour = 3
    @State private var retention = 14

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.patrol) {
                Text("更改自动保存").font(.callout).foregroundStyle(.secondary)
                Button("查看整盘分析") { model.navigate(page: .agent) }
            }
            ScrollView {
                HStack(alignment: .top, spacing: 18) {
                    WorkspaceCard("静默增量扫描") {
                        Toggle("每天自动扫描", isOn: Binding(get: { preferences.dailyHour != nil }, set: {
                            preferences.intervalHours = 0
                            preferences.dailyHour = $0 ? hour : nil
                        }))
                        Picker("计划时间", selection: $hour) {
                            ForEach(0..<24, id: \.self) { Text(String(format: "%02d:00", $0)).tag($0) }
                        }.onChange(of: hour) { _, new in
                            if preferences.dailyHour != nil { preferences.dailyHour = new }
                        }
                        Divider()
                        Toggle("仅接通电源时", isOn: Binding(get: { preferences.powerOnly != false }, set: { preferences.powerOnly = $0 }))
                        Toggle("仅空闲两分钟后", isOn: Binding(get: { preferences.idleOnly != false }, set: { preferences.idleOnly = $0 }))
                        Text("应用运行时生效，不唤醒电脑。当天错过后在满足条件时补扫一次。首次扫描或事件丢失时可能需要全量重扫。")
                            .foregroundStyle(.secondary).lineSpacing(4)
                        Button("查看扫描成本") { model.navigate(page: .storage) }
                    }
                    WorkspaceCard("分析偏好") {
                        HStack {
                            AgentIcon(kind: model.config.ai.kind)
                            Text(model.config.ai.backendTitle).lineLimit(1)
                            Spacer()
                            Button("配置 Agent") {
                                model.navigate(page: .settings)
                                model.settingsFocus = .ai
                            }
                        }
                        Divider()
                        Picker("优先查看", selection: Binding(get: { preferences.priority ?? "growth" }, set: { preferences.priority = $0 })) {
                            Text("增长较快").tag("growth")
                            Text("经常清理").tag("history")
                            Text("占用较大").tag("size")
                        }
                        Picker("重点增长阈值", selection: $preferences.minimumMB) {
                            ForEach([20, 100, 200, 500, 1000], id: \.self) { Text("\($0) MB").tag($0) }
                        }
                        Picker("AI 临时文件保留期", selection: Binding(get: { retention }, set: { days in
                            retention = days
                            model.updateConfig { config in
                                for rule in DeveloperProfile.ai.rules {
                                    config.ruleOverrides[rule.id, default: RuleOverride()].olderThanDays = days
                                }
                            }
                            model.evaluateRules()
                        })) {
                            ForEach(Array(Set([7,14,30,60,90,retention])).sorted(), id: \.self) { Text("\($0) 天").tag($0) }
                        }
                        Text("仅对已启用的 Codex 和 Claude 缓存规则生效。").font(.callout).foregroundStyle(.secondary)
                        Divider()
                        Toggle("扫描后自动调用 AI", isOn: $preferences.autoAI)
                        Text("本地分析随快照更新。开启后，每次主磁盘扫描完成还会向 \(model.config.ai.backendTitle) 发送路径编号、类别、容量变化、清理统计和下方文字。")
                            .foregroundStyle(.secondary).lineSpacing(4)
                        Text("告诉 Agent 你的习惯").font(.headline)
                        TextField("例如，保留正在使用的开发环境", text: $preferences.instructions, axis: .vertical)
                            .lineLimit(3...6).textFieldStyle(.roundedBorder)

                    }
                }.toggleStyle(.switch).padding(22)
            }
        }
        .onChange(of: preferences) { _, newValue in
            model.updateConfig { config in
                let watch = config.patrol.watch
                config.patrol = newValue
                config.patrol.watch = watch
            }
        }
        .onAppear {
            hour = preferences.dailyHour ?? 3
            retention = model.config.ruleOverrides["ai.codex-tmp"]?.olderThanDays ?? 14
        }
    }
}
