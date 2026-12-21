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
                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                Button("编辑偏好") { model.navigate(page: .patrol) }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                Button("选择开发类型") { model.navigate(page: .profiles) }
                    .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
            }
            ScrollView {
                if let advice = model.advice {
                    VStack(spacing: 18) {
                        // 顶部 Apple Intelligence 归因摘要玻璃卡
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 10) {
                                AppleIconBadge(symbol: "sparkles", colors: [.purple, WorkspaceStyle.accent], size: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("本地零上传归因摘要 · 快照 #\(advice.session.id)")
                                        .font(.system(size: 14, weight: .bold))
                                    Text("基于本机 SQLite 快照视图实时计算，外部模型默认关闭")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(model.patrolBusy ? "分析中…" : "发送摘要给 " + model.config.ai.backendTitle) {
                                    model.askAgent()
                                }
                                .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                                .disabled(model.patrolBusy)
                            }
                            Text(advice.summary)
                                .font(.system(size: 13.5))
                                .lineSpacing(4)
                                .fixedSize(horizontal: false, vertical: true)
                            if !model.patrolText.isEmpty {
                                Divider().opacity(0.45)
                                Text(verbatim: model.patrolText)
                                    .textSelection(.enabled)
                                    .lineSpacing(4)
                            }
                            if let error = model.patrolError {
                                Text(error).foregroundStyle(.red).textSelection(.enabled)
                            }
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            LinearGradient(
                                colors: [WorkspaceStyle.indigo.opacity(0.14), WorkspaceStyle.accent.opacity(0.06)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: RoundedRectangle(cornerRadius: SpatialMetrics.cardRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: SpatialMetrics.cardRadius, style: .continuous)
                                .strokeBorder(WorkspaceStyle.indigo.opacity(0.30), lineWidth: 0.75)
                        )

                        // Inset Grouped 发现与清理习惯分组列表
                        HStack(alignment: .top, spacing: 18) {
                            AppleGroupedSection(title: "值得优先查看", trailing: "所有清理均需手动确认") {
                                if advice.suggestions.isEmpty {
                                    Text("没有符合条件的记录")
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(16)
                                } else {
                                    ForEach(Array(advice.suggestions.enumerated()), id: \.element.id) { idx, row in
                                        if idx > 0 { Divider().padding(.leading, 54).opacity(0.5) }
                                        groupedItem(row, reason: true, symbol: "arrow.up.right.circle.fill", colors: [.orange, .pink])
                                    }
                                }
                            }

                            VStack(spacing: 16) {
                                AppleGroupedSection(title: "清理习惯", trailing: advice.runID.map { "最近批次 #\($0)" }) {
                                    let habitRows = advice.evidence.filter { $0.count != nil }.sorted { ($0.count ?? 0) > ($1.count ?? 0) }.prefix(5)
                                    if habitRows.isEmpty {
                                        Text("还没有已结束的清理记录。")
                                            .foregroundStyle(.secondary)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(16)
                                    } else {
                                        ForEach(Array(habitRows.enumerated()), id: \.element.id) { idx, row in
                                            if idx > 0 { Divider().padding(.leading, 54).opacity(0.5) }
                                            groupedItem(row, reason: false, symbol: "clock.arrow.circlepath", colors: [.blue, .cyan])
                                        }
                                    }
                                    Divider().opacity(0.45)
                                    HStack {
                                        Spacer()
                                        Button("查看全部记录") { model.navigate(page: .history) }
                                            .buttonStyle(.borderless)
                                            .foregroundStyle(WorkspaceStyle.accent)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                }

                                AppleGroupedSection(title: "透明分析依据") {
                                    VStack(alignment: .leading, spacing: 8) {
                                        ForEach(advice.queries.indices, id: \.self) { i in
                                            DisclosureGroup(CLIPage.display(advice.queries[i])) {
                                                output(advice.outputs[i])
                                            }
                                            .font(.callout.monospaced())
                                        }
                                        DisclosureGroup("预览完整脱敏提示词") { output(advice.prompt) }
                                    }
                                    .padding(16)
                                }
                            }
                        }
                    }
                    .padding(22)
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

    private func groupedItem(_ row: DiskAdvice.Evidence, reason: Bool, symbol: String, colors: [Color]) -> some View {
        HStack(alignment: .top, spacing: 11) {
            AppleIconBadge(symbol: symbol, colors: colors, size: 26)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(verbatim: PathUtil.display(row.path))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.path)
                    Spacer(minLength: 6)
                    Button("定位") { model.reveal(inDisk: row.path) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                }
                Text(row.basis).font(.caption).foregroundStyle(.secondary)
                if reason {
                    Text(row.suggestion)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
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
                    .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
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
