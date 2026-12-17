import MSMCore
import SwiftUI

/// 清理面板：按文件夹列出规则建议、AI 建议、自定义清理项和官方命令。
/// 安全 / AI 默认勾选，需确认和自定义默认不勾；命令单独确认执行。
struct CleanupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var scope: String

    @State private var checked = Set<String>()
    @State private var wholeMode: [String: Bool] = [:]
    @State private var appliedAt: Date?
    @State private var confirmPlan: CleanupPlan?
    @State private var commandPlan: CleanupPlan?

    private var safeFolders: [CleanupFolder] {
        model.ruleFolders.filter { underScope($0.path) && $0.risk == .safe }
    }

    private var reviewFolders: [CleanupFolder] {
        model.ruleFolders.filter { underScope($0.path) && $0.risk != .safe }
    }

    private var aiFolders: [CleanupFolder] {
        model.aiFolders(under: scope)
    }

    private var customFolders: [CleanupFolder] {
        model.customFolders.filter { underScope($0.path) }
    }

    private var commandRows: [RuleEvaluation] {
        model.evaluations.filter { evaluation in
            guard evaluation.rule.enabled, case .command = evaluation.rule.target else { return false }
            return evaluation.removable.contains { PathUtil.isSameOrAncestor(scope, of: $0.path) }
        }
    }

    var body: some View {
        Group {
            if let plan = confirmPlan {
                confirmView(plan)
            } else {
                listView
            }
        }
        .frame(minWidth: 860, idealWidth: 960, minHeight: 600, idealHeight: 740)
        .onAppear { applyDefaultSelectionIfNeeded() }
        .onChange(of: model.evaluatedAt) { _, _ in applyDefaultSelection() }
        .sheet(item: Binding(get: { commandPlan.map(PlanBox.init) }, set: { commandPlan = $0?.plan })) { box in
            PlanConfirmSheet(plan: box.plan)
        }
    }

    private func underScope(_ path: String) -> Bool {
        PathUtil.isSameOrAncestor(scope, of: path)
    }

    // MARK: - 列表

    private var listView: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("清理 \(PathUtil.display(scope))")
                    .font(.title3.weight(.semibold))
                Text("按文件夹列出 · 已选 \(checkedFolderCount) 个文件夹，预计释放 \(Format.bytes(selectedBytes))")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if safeFolders.isEmpty, reviewFolders.isEmpty, aiFolders.isEmpty, customFolders.isEmpty, commandRows.isEmpty {
                        Text("\(PathUtil.display(scope)) 下没有规则或 AI 建议可清理的内容")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 30)
                            .frame(maxWidth: .infinity)
                    }
                    group(title: "规则建议 · 安全", hint: "默认勾选", folders: safeFolders, prefix: "rule")
                    group(title: "AI 建议删除", hint: "默认勾选", folders: aiFolders, prefix: "ai")
                    group(title: "规则建议 · 需确认", hint: "默认不勾", folders: reviewFolders, prefix: "rule")
                    customGroup
                    commandGroup
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("恢复默认勾选") { applyDefaultSelection() }
            Button("全不选") { checked.removeAll() }
            Spacer()
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("清理 \(checkedFolderCount) 个文件夹…") {
                confirmPlan = buildPlan()
            }
            .buttonStyle(.borderedProminent)
            .disabled(checkedFolderCount == 0)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func group(title: String, hint: String, folders: [CleanupFolder], prefix: String) -> some View {
        if !folders.isEmpty {
            let keys = folders.map { key(for: $0, prefix: prefix) }
            let on = keys.allSatisfy { checked.contains($0) }
            let part = !on && keys.contains { checked.contains($0) }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    TriBox(style: on ? .on : (part ? .part : .off)) {
                        if on { checked.subtract(keys) } else { checked.formUnion(keys) }
                    }
                    Text(title).font(.body.weight(.semibold))
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(folders) { folder in
                    folderRow(folder, key: key(for: folder, prefix: prefix), prefix: prefix)
                }
            }
            .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func folderRow(_ folder: CleanupFolder, key: String, prefix: String) -> some View {
        let isAI = prefix == "ai"
        let isCustom = prefix == "custom"
        let isChecked = checked.contains(key)
        HStack(spacing: 8) {
            TriBox(style: isChecked ? .on : .off) {
                if isChecked { checked.remove(key) } else { checked.insert(key) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(PathUtil.display(folder.path))
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(isAI ? "AI 建议删除" : folder.ruleTitle)\(folder.note.map { " · \($0)" } ?? "")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if isCustom {
                (model.customRule(for: folder.path).map { rule in
                    Button("移出清理项") { model.removeCustomRule(rule.id) }
                        .controlSize(.small)
                })
            } else if !isAI {
                methodControl(folder, key: key)
            } else {
                Text("整个文件夹").font(.caption).foregroundStyle(.secondary)
            }
            Text(Format.bytes(rowBytes(folder, key: key, isAI: isAI)))
                .font(.body.weight(.semibold).monospacedDigit())
                .frame(width: 86, alignment: .trailing)
        }
        .padding(8)
        .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func methodControl(_ folder: CleanupFolder, key: String) -> some View {
        if !folder.partialPaths.isEmpty, folder.allowWhole {
            Picker("", selection: Binding(
                get: { wholeMode[key] ?? false },
                set: { wholeMode[key] = $0 }
            )) {
                Text(partialDescription(folder)).tag(false)
                Text("整个文件夹").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)
        } else if !folder.partialPaths.isEmpty {
            Text(partialDescription(folder)).font(.caption).foregroundStyle(.secondary)
        } else {
            Text("整个文件夹").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var customGroup: some View {
        Group {
            if !customFolders.isEmpty {
                let keys = customFolders.map { key(for: $0, prefix: "custom") }
                let on = keys.allSatisfy { checked.contains($0) }
                let part = !on && keys.contains { checked.contains($0) }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        TriBox(style: on ? .on : (part ? .part : .off)) {
                            if on { checked.subtract(keys) } else { checked.formUnion(keys) }
                        }
                        Text("自定义清理项").font(.body.weight(.semibold))
                        Text("默认不勾").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(customFolders) { folder in
                        folderRow(folder, key: key(for: folder, prefix: "custom"), prefix: "custom")
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private var commandGroup: some View {
        Group {
            if !commandRows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Text("官方清理命令").font(.body.weight(.semibold))
                        Text("执行后才知道释放量").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(commandRows) { evaluation in
                        commandRow(evaluation)
                    }
                }
                .padding(.top, 8)
            }
        }
    }

    private func commandRow(_ evaluation: RuleEvaluation) -> some View {
        let command: CommandTarget
        if case .command(let target) = evaluation.rule.target { command = target } else {
            command = CommandTarget(executable: "", arguments: [], measurePaths: [])
        }
        return HStack(spacing: 8) {
            Color.clear.frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(evaluation.rule.title).font(.body.weight(.semibold))
                Text(command.commandLine).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button("执行…") {
                commandPlan = CleanupPlan(title: "执行 \(evaluation.rule.title)", items: [PlanItem(
                    id: "command:" + evaluation.rule.id, title: evaluation.rule.title, ruleID: evaluation.rule.id,
                    action: .command(command), estimatedBytes: 0, risk: evaluation.rule.risk,
                    reason: "执行 \(command.commandLine)", alwaysDelete: evaluation.rule.alwaysDelete
                )])
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - 勾选与计划

    private func key(for folder: CleanupFolder, prefix: String) -> String {
        prefix + ":" + folder.id
    }

    private func rowBytes(_ folder: CleanupFolder, key: String, isAI: Bool) -> Int64 {
        if isAI || folder.partialPaths.isEmpty { return folder.wholeBytes }
        return (wholeMode[key] ?? false) ? folder.wholeBytes : folder.partialBytes
    }

    private var checkedFolderCount: Int {
        allKeys.filter { checked.contains($0) }.count
    }

    private var selectedBytes: Int64 {
        var total: Int64 = 0
        for folder in safeFolders + reviewFolders {
            let key = key(for: folder, prefix: "rule")
            if checked.contains(key) { total += rowBytes(folder, key: key, isAI: false) }
        }
        for folder in aiFolders where checked.contains(key(for: folder, prefix: "ai")) {
            total += folder.wholeBytes
        }
        for folder in customFolders where checked.contains(key(for: folder, prefix: "custom")) {
            total += folder.wholeBytes
        }
        return total
    }

    private var allKeys: [String] {
        safeFolders.map { key(for: $0, prefix: "rule") }
            + reviewFolders.map { key(for: $0, prefix: "rule") }
            + aiFolders.map { key(for: $0, prefix: "ai") }
            + customFolders.map { key(for: $0, prefix: "custom") }
    }

    private func applyDefaultSelectionIfNeeded() {
        guard appliedAt != model.evaluatedAt else { return }
        applyDefaultSelection()
    }

    private func applyDefaultSelection() {
        var next = Set<String>()
        for folder in safeFolders {
            next.insert(key(for: folder, prefix: "rule"))
            wholeMode[key(for: folder, prefix: "rule")] = folder.partialPaths.isEmpty
        }
        for folder in reviewFolders {
            wholeMode[key(for: folder, prefix: "rule")] = folder.partialPaths.isEmpty
        }
        for folder in aiFolders {
            next.insert(key(for: folder, prefix: "ai"))
        }
        checked = next
        appliedAt = model.evaluatedAt
    }

    private func buildPlan() -> CleanupPlan {
        var items: [PlanItem] = []
        if let engine = model.engine {
            let selected = (safeFolders + reviewFolders).compactMap { folder -> (CleanupFolder, Bool)? in
                let key = key(for: folder, prefix: "rule")
                guard checked.contains(key) else { return nil }
                return (folder, wholeMode[key] ?? false)
            }
            if !selected.isEmpty {
                items += engine.rules.plan(folders: selected, title: "清理 \(PathUtil.display(scope))").items
            }
        }
        for folder in aiFolders where checked.contains(key(for: folder, prefix: "ai")) {
            items.append(PlanItem(
                id: "path:" + folder.path, title: "AI 建议删除：\(PathUtil.lastComponent(folder.path))", ruleID: nil,
                action: .removePath(folder.path), estimatedBytes: folder.wholeBytes, risk: .review,
                reason: "AI 分析：\(folder.note ?? "")", alwaysDelete: false
            ))
        }
        for folder in customFolders where checked.contains(key(for: folder, prefix: "custom")) {
            items.append(PlanItem(
                id: "path:" + folder.path, title: "自定义清理项：\(PathUtil.lastComponent(folder.path))",
                ruleID: model.customRule(for: folder.path)?.id, action: .removePath(folder.path),
                estimatedBytes: folder.wholeBytes, risk: .review, reason: "自定义清理项", alwaysDelete: false
            ))
        }
        return CleanupPlan(title: "清理 \(PathUtil.display(scope))", items: items)
    }

    private func partialDescription(_ folder: CleanupFolder) -> String {
        guard let rule = model.engine?.rules.rule(id: folder.ruleID) else { return "只清旧的" }
        switch rule.target {
        case .aged(let target): return "只清 \(target.olderThanDays) 天没更新的"
        case .versioned: return "只清旧版本"
        default: return "只清旧的"
        }
    }

    // MARK: - 确认

    private func confirmView(_ plan: CleanupPlan) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("确认清理 \(plan.items.count) 个文件夹")
                    .font(.title3.weight(.semibold))
                Text("预计释放 \(Format.bytes(plan.estimatedBytes))。清理完直接用删除结果更新缓存，不再重新扫描。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            Divider()

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(plan.items) { item in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(PathUtil.display(item.action.primaryPath))
                                    .font(.body.weight(.semibold))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(item.reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 8)
                            Text(howText(item.action))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(width: 150, alignment: .leading)
                            Text(Format.bytes(item.estimatedBytes))
                                .font(.body.weight(.semibold).monospacedDigit())
                                .frame(width: 86, alignment: .trailing)
                        }
                        .padding(8)
                        .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(18)
            }
            Divider()
            confirmFooter(plan)
        }
    }

    private func howText(_ action: PlanAction) -> String {
        switch action {
        case .removeChildren: "只清旧的"
        case .removePath: "整个文件夹"
        case .command: "官方命令"
        case .git: "仓库操作"
        }
    }

    private func confirmFooter(_ plan: CleanupPlan) -> some View {
        ConfirmFooter(plan: plan, isCleaning: model.isCleaning) {
            confirmPlan = nil
        } onConfirm: { mode in
            dismiss()
            model.execute(plan, mode: mode)
        }
    }
}

private struct ConfirmFooter: View {
    @Environment(AppModel.self) private var model
    var plan: CleanupPlan
    var isCleaning: Bool
    var cancel: () -> Void
    var onConfirm: (DeletionMode) -> Void

    @State private var mode: DeletionMode = .trash

    var body: some View {
        HStack(spacing: 10) {
            Picker("删除方式", selection: $mode) {
                ForEach(DeletionMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 230)
            Text(mode == .trash ? "移入废纸篓不会立即释放空间" : "直接删除不可恢复")
                .font(.caption)
                .foregroundStyle(mode == .trash ? Color.orange : Color.red)
            Spacer()
            Button("取消", action: cancel)
                .keyboardShortcut(.cancelAction)
            Button(isCleaning ? "加入清理队列" : "确认清理") {
                onConfirm(mode)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .onAppear { mode = model.deletionMode() }
    }
}

private enum TriBoxStyle { case off, on, part }

private struct TriBox: View {
    var style: TriBoxStyle
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: style == .on ? "checkmark.square.fill" : (style == .part ? "minus.square.fill" : "square"))
                .font(.system(size: 15))
                .foregroundStyle(style == .off ? Color.secondary : Color.accentColor)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
