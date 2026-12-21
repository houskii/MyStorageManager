import MSMCore
import SwiftUI

/// 一次清理只接受本页的明确选择。规则、关注目录和历史 AI 回复都不能代替勾选。
struct CleanupView: View {
    @Environment(AppModel.self) private var model
    var scope: String

    @State private var selection = CleanupSelection()
    @State private var confirmPlan: CleanupPlan?
    @State private var manualSheetPlan: CleanupPlan?
    @State private var pendingMode: DeletionMode?
    @State private var aiTask: Task<Void,Never>?
    @State private var aiToken = UUID()
    @State private var aiNotice = ""
    @State private var aiPlan = false

    private var busy: Bool { model.isEvaluating || model.isScanning || model.isCleaning || model.lockBusy }

    private var enabledIDs: Set<String> {
        Set((model.engine?.rules.effectiveRules() ?? []).filter(\.enabled).map(\.id))
    }

    var body: some View {
        VStack(spacing: 0) {
            if let plan = confirmPlan {
                confirmation(plan)
            } else {
                candidates
            }
        }
        .onAppear { reset() }
        .onDisappear { reset() }
        .onChange(of: scope) { reset() }
        .onChange(of: model.evaluatedAt) { reset() }
        .onChange(of: model.config) { reset() }
        .onChange(of: busy) { if busy { reset() } }
        .sheet(item: Binding(get: { manualSheetPlan.map(PlanBox.init) }, set: { manualSheetPlan = $0?.plan })) { box in
            PlanConfirmSheet(plan: box.plan)
        }
    }

    private func reset() {
        aiToken = UUID()
        aiTask?.cancel()
        aiTask = nil
        aiNotice = ""
        aiPlan = false
        pendingMode = nil
        selection = CleanupSelection()
        confirmPlan = nil
    }

    private func prepare(_ plan: CleanupPlan) {
        guard let engine = model.engine else { return }
        let token = UUID()
        aiToken = token
        aiNotice = ""
        let config = model.config
        aiTask = Task {
            defer { if token == aiToken { aiTask = nil } }
            do {
                let result = try await AICleanup.plan(plan, config: config, workDirectory: engine.paths.aiWorkDirectory)
                guard token == aiToken, !Task.isCancelled, model.page == .cleanup, model.config == config, !busy else { return }
                if result.items.isEmpty {
                    aiNotice = "没有符合规则的项目，未执行清理。"
                } else {
                    aiPlan = true
                    confirmPlan = result
                }
            } catch {
                if token == aiToken { aiNotice = error.localizedDescription }
            }
        }
    }

    private func back() {
        reset()
        if model.canGoBack { model.goBack() } else { model.navigate(page: .disk) }
    }

    private var candidates: some View {
        let enabled = enabledIDs
        let underScope: (CleanupFolder) -> Bool = { enabled.contains($0.ruleID) && PathUtil.isSameOrAncestor(scope, of: $0.path) }
        let rules = model.ruleFolders.filter(underScope)
        let custom = model.customFolders.filter(underScope)
        let commands = model.evaluations.filter { evaluation in
            guard enabled.contains(evaluation.id), evaluation.rule.enabled, case .command = evaluation.rule.target else { return false }
            return evaluation.removable.contains { PathUtil.isSameOrAncestor(scope, of: $0.path) }
        }
        let chosen = selection.selected(from: rules + custom)
        let total = chosen.reduce(Int64(0)) { $0 + ($1.whole ? $1.folder.wholeBytes : $1.folder.partialBytes) }
        return VStack(spacing: 0) {
            WorkspaceHeader(.cleanup) {
                Button("取消", action: back)
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                    .keyboardShortcut(.cancelAction)
                if aiTask != nil {
                    ProgressView().controlSize(.small)
                    Button("停止筛选") { reset() }
                        .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                } else {
                    if !chosen.contains(where: { model.customRule(for: $0.folder.path)?.cleanupInstruction != nil }) {
                        Button("手动预览") {
                            confirmPlan = model.engine?.rules.plan(folders: chosen, title: "清理 \(PathUtil.display(scope))")
                        }
                        .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                        .disabled(chosen.isEmpty || busy)
                    }
                    Button("AI 按规则清理") {
                        if let plan = model.engine?.rules.plan(folders: chosen, title: "AI 规则清理") { prepare(plan) }
                    }
                    .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                    .disabled(chosen.isEmpty || busy)
                }
            }
            ScrollView {
                WorkspaceCard("") {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text("已选 \(chosen.count) 项 · \(PathUtil.display(scope))")
                                .lineLimit(1).truncationMode(.middle)
                            Spacer()
                            if !chosen.isEmpty { Button("清空选择", action: reset) }
                            Button("选择开发类型") { model.navigate(page: .profiles) }
                        }
                        Text(Format.bytes(total)).font(.title.bold()).monospacedDigit().foregroundStyle(WorkspaceStyle.accent)
                        if !aiNotice.isEmpty { Text(aiNotice).foregroundStyle(.orange) }
                        Text("AI 接收规则、编号、类型、大小和修改时间。核对清单后，按各项指定的方式处理。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(WorkspaceStyle.accent.opacity(0.075), in: RoundedRectangle(cornerRadius: 11))

                    if !model.manualCleanupQueue.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("手动待清理 · \(model.manualCleanupQueue.count) 项", systemImage: "tray.full.fill")
                                    .font(.headline).foregroundStyle(.orange)
                                Text(Format.bytes(model.manualCleanupTotalBytes))
                                    .font(.headline).monospacedDigit().foregroundStyle(.secondary)
                                Spacer()
                                Button("清空") { model.clearCleanupQueue() }
                                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                                Button("一键清理这 \(model.manualCleanupQueue.count) 项…") {
                                    let plan = model.manualCleanupPlan()
                                    if !plan.items.isEmpty { manualSheetPlan = plan }
                                }
                                .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
                                .disabled(busy)
                            }
                            ForEach(model.manualCleanupQueue) { item in
                                HStack(spacing: 10) {
                                    Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                                        .foregroundStyle(DiskStyle.tone(item.name))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(PathUtil.display(item.path)).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                    }
                                    Spacer(minLength: 8)
                                    Text(Format.bytes(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                                    Button("移出") { model.removeFromCleanupQueue([item.path]) }.controlSize(.small)
                                }
                                Divider()
                            }
                        }
                        .padding(14)
                        .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    }

                    if busy {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(model.isCleaning ? "正在清理…" : (model.isScanning ? "正在扫描…" : "正在评估规则…"))
                        }
                    } else if rules.isEmpty && custom.isEmpty && commands.isEmpty {
                        Text(enabled.isEmpty ? "尚未启用清理规则。可以按开发类型选择，也可以只查看磁盘空间。"
                             : "当前范围内没有符合已启用规则的清理项。")
                            .foregroundStyle(.secondary).padding(.vertical, 14)
                    } else {
                        group("可重建", folders: rules.filter { $0.risk == .safe })
                        group("需确认", folders: rules.filter { $0.risk != .safe })
                        group("自定义清理项", folders: custom, custom: true)
                        if !commands.isEmpty {
                            Text("官方清理命令 · 单独确认执行").font(.headline)
                            ForEach(commands) { evaluation in commandRow(evaluation) }
                        }
                    }
                }.padding(24).disabled(aiTask != nil)
            }
        }
    }

    @ViewBuilder private func group(_ title: String, folders: [CleanupFolder], custom: Bool = false) -> some View {
        if !folders.isEmpty {
            Text("\(title) · \(folders.count) 项").font(.headline).padding(.top, 6)
            ForEach(folders) { folder in
                HStack(spacing: 12) {
                    Toggle(isOn: Binding(
                        get: { selection.checked.contains(folder.id) },
                        set: { selection.setChecked($0, folder: folder) }
                    )) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(PathUtil.display(folder.path)).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                            HStack {
                                if custom {
                                    Label(folder.ruleTitle, systemImage: "tag.fill").font(.caption.weight(.medium))
                                        .padding(.horizontal, 7).padding(.vertical, 3).foregroundStyle(WorkspaceStyle.accent)
                                        .background(WorkspaceStyle.accent.opacity(0.1), in: Capsule())
                                }
                                Text(custom ? folder.note ?? "" : [folder.ruleTitle, folder.note].compactMap { $0 }.joined(separator: " · "))
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }.toggleStyle(.checkbox)
                    Spacer(minLength: 4)
                    if custom {
                        Button("编辑") { model.editRules([folder.path]) }.controlSize(.small)
                        Button("移出清理项") {
                            reset()
                            model.removeCustomRule(folder.ruleID)
                        }.controlSize(.small)
                    }
                    if let rule = model.customRule(for: folder.path), custom, rule.cleanupInstruction != nil {
                        Text((rule.cleanupMode ?? model.deletionMode()).title)
                            .font(.callout).foregroundStyle(rule.cleanupMode == .delete ? Color.orange : Color.secondary)
                    } else if !folder.partialPaths.isEmpty && folder.allowWhole {
                        Picker("清理范围", selection: Binding(
                            get: { selection.whole.contains(folder.id) },
                            set: { selection.setWhole($0, folder: folder) }
                        )) {
                            Text("只清旧的").tag(false)
                            Text("整个文件夹").tag(true)
                        }.labelsHidden().frame(width: 120)
                    } else {
                        Text(folder.partialPaths.isEmpty ? "整个文件夹" : "仅过期项 · \(folder.partialPaths.count)")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Text(Format.bytes(selection.useWhole(folder) ? folder.wholeBytes : folder.partialBytes))
                        .fontWeight(.semibold).monospacedDigit().frame(width: 86, alignment: .trailing)
                }
                Divider()
            }
        }
    }

    @ViewBuilder private func commandRow(_ evaluation: RuleEvaluation) -> some View {
        if case .command(let command) = evaluation.rule.target {
            HStack {
                VStack(alignment: .leading) {
                    Text(evaluation.rule.title).fontWeight(.semibold)
                    Text(command.commandLine).font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                Button("查看命令…") {
                    confirmPlan = model.engine?.rules.plan(from: [evaluation])
                }
            }
        }
    }

    @ViewBuilder private func confirmation(_ plan: CleanupPlan) -> some View {
        WorkspaceHeader(.cleanup) {
            Text("确认清理 · \(plan.items.count) 项").font(.headline)
        }
        ScrollView {
            WorkspaceCard(plan.isCommand ? "官方命令 · 释放量以执行结果为准" : "预计移除 \(Format.bytes(plan.estimatedBytes))") {
                ForEach(plan.items) { item in
                    HStack {
                        Text(PathUtil.display(item.action.primaryPath)).fontWeight(.semibold).textSelection(.enabled)
                        Spacer()
                        if aiPlan {
                            let method = item.mode(fallback: model.deletionMode())
                            Text(method.title).foregroundStyle(method == .delete ? Color.orange : WorkspaceStyle.accent)
                        }
                        if !plan.isCommand { Text(Format.bytes(item.estimatedBytes)).monospacedDigit() }
                    }
                    if let rule = model.config.customRules.first(where: { $0.id == item.ruleID }),
                       let instruction = rule.cleanupInstruction {
                        Label(rule.title + " · " + instruction, systemImage: "tag")
                    }
                    Text(item.reason).font(.callout).foregroundStyle(.secondary)
                    if case .removeChildren(_, let children) = item.action {
                        DisclosureGroup("只移除以下 \(children.count) 项") {
                            LazyVStack(alignment: .leading) {
                                ForEach(children, id: \.self) { path in Text(PathUtil.lastComponent(path)).textSelection(.enabled) }
                            }
                        }
                    }
                    Divider()
                }
            }.padding(24)
        }
        Divider()
        ConfirmFooter(command: plan.isCommand, lockedModes: aiPlan, deletes: plan.items.contains { $0.mode(fallback: model.deletionMode()) == .delete }, validating: pendingMode != nil) {
            pendingMode = nil
            aiPlan = false
            confirmPlan = nil
        } onConfirm: { mode in
            pendingMode = mode
        }
        .disabled(busy || plan.items.isEmpty)
        .task(id: pendingMode) {
            guard let mode = pendingMode, let engine = model.engine else { return }
            let requireFingerprint = aiPlan
            let valid = await Task.detached {
                engine.rules.isCurrent(plan) && (!requireFingerprint || AICleanup.isUnchanged(plan))
            }.value
            guard !Task.isCancelled, pendingMode == mode, !busy, model.page == .cleanup else { return }
            reset()
            guard valid else {
                model.toast = "规则或候选已变化，请重新核对"
                model.evaluateRules()
                return
            }
            model.execute(plan, mode: mode)
            model.navigate(page: .disk)
        }
    }
}

private extension CleanupPlan {
    var isCommand: Bool { items.contains { $0.action.kind == "command" } }
}

private struct ConfirmFooter: View {
    @Environment(AppModel.self) private var model
    var command: Bool
    var lockedModes: Bool
    var deletes: Bool
    var validating: Bool
    var cancel: () -> Void
    var onConfirm: (DeletionMode) -> Void

    @State private var mode: DeletionMode = .trash

    var body: some View {
        HStack(spacing: 10) {
            if lockedModes {
                Text(deletes ? "包含直接删除项，无法从废纸篓恢复" : "所选项目将移入废纸篓")
                    .foregroundStyle(deletes ? Color.orange : Color.secondary)
            } else if command {
                Text("由工具直接执行，无法从废纸篓恢复").foregroundStyle(.orange)
            } else {
                GlassSegmentedControl(
                    selection: $mode,
                    items: DeletionMode.allCases.map { .init(value: $0, title: $0.title) }
                )
                Text(mode == .trash ? "移入废纸篓不会立即释放空间" : "直接删除不可恢复")
                    .font(.caption)
                    .foregroundStyle(mode == .trash ? Color.orange : Color.red)
            }
            Spacer()
            Button("返回候选", action: cancel)
                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                .keyboardShortcut(.cancelAction)
            Button(validating ? "正在核对…" : (command ? "确认执行" : "确认清理")) {
                onConfirm(command || (lockedModes && deletes) ? .delete : mode)
            }
            .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
            .disabled(validating)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .onAppear { mode = model.deletionMode() }
    }
}
