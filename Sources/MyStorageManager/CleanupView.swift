import MSMCore
import SwiftUI

/// 一次清理只接受本页的明确选择。规则、关注目录和历史 AI 回复都不能代替勾选。
struct CleanupView: View {
    @Environment(AppModel.self) private var model
    var scope: String

    @State private var selection = CleanupSelection()
    @State private var confirmPlan: CleanupPlan?
    @State private var pendingMode: DeletionMode?

    private var busy: Bool { model.isEvaluating || model.isScanning || model.isCleaning }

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
        .onChange(of: scope) { reset() }
        .onChange(of: model.evaluatedAt) { reset() }
        .onChange(of: model.config) { reset() }
        .onChange(of: busy) { if busy { reset() } }
    }

    private func reset() {
        pendingMode = nil
        selection = CleanupSelection()
        confirmPlan = nil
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
                Button("取消", action: back).keyboardShortcut(.cancelAction)
                Button("预览清理 · \(Format.bytes(total))") {
                    confirmPlan = model.engine?.rules.plan(folders: chosen, title: "清理 \(PathUtil.display(scope))")
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosen.isEmpty || busy)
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
                        Text("只列出已启用规则的候选。请逐项勾选，预览后还需确认才能执行。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .background(WorkspaceStyle.accent.opacity(0.075), in: RoundedRectangle(cornerRadius: 11))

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
                }.padding(24)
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
                            Text([folder.ruleTitle, folder.note].compactMap { $0 }.joined(separator: " · "))
                                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }.toggleStyle(.checkbox)
                    Spacer(minLength: 4)
                    if custom {
                        Button("移出清理项") {
                            reset()
                            model.removeCustomRule(folder.ruleID)
                        }.controlSize(.small)
                    }
                    if !folder.partialPaths.isEmpty && folder.allowWhole {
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
                        if !plan.isCommand { Text(Format.bytes(item.estimatedBytes)).monospacedDigit() }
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
        ConfirmFooter(command: plan.isCommand, validating: pendingMode != nil) {
            pendingMode = nil
            confirmPlan = nil
        } onConfirm: { mode in
            pendingMode = mode
        }
        .disabled(busy || plan.items.isEmpty)
        .task(id: pendingMode) {
            guard let mode = pendingMode, let engine = model.engine else { return }
            let valid = await Task.detached { engine.rules.isCurrent(plan) }.value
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
    var validating: Bool
    var cancel: () -> Void
    var onConfirm: (DeletionMode) -> Void

    @State private var mode: DeletionMode = .trash

    var body: some View {
        HStack(spacing: 10) {
            if command {
                Text("由工具直接执行，无法从废纸篓恢复").foregroundStyle(.orange)
            } else {
                Picker("删除方式", selection: $mode) {
                    ForEach(DeletionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 230)
                Text(mode == .trash ? "移入废纸篓不会立即释放空间" : "直接删除不可恢复")
                    .font(.caption)
                    .foregroundStyle(mode == .trash ? Color.orange : Color.red)
            }
            Spacer()
            Button("返回候选", action: cancel)
                .keyboardShortcut(.cancelAction)
            Button(validating ? "正在核对…" : (command ? "确认执行" : "确认清理")) {
                onConfirm(command ? .delete : mode)
            }
            .buttonStyle(.borderedProminent)
            .disabled(validating)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .onAppear { mode = model.deletionMode() }
    }
}
