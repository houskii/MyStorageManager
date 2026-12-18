import MSMCore
import SwiftUI

struct CustomRuleSheet: View {
    @Environment(AppModel.self) private var model
    let paths: [String]
    let dismissSheet: () -> Void
    @State private var tag = ""
    @State private var instruction = ""
    @State private var mode: DeletionMode = .trash
    @State private var error = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("自定义清理项").font(.title3.weight(.semibold))
                Spacer()
                Text("\(paths.count) 个目录").font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("目标目录").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        ForEach(paths, id: \.self) { path in
                            Label(PathUtil.display(path), systemImage: "folder.fill")
                                .font(.callout)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 8))

                    LabeledContent("标签") {
                        TextField("例如 构建日志", text: $tag).textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("清理条件（选填，留空则默认清理整个目录）")
                            .font(.callout.weight(.medium))
                        TextField("留空 = 默认整目录清理；或填写条件让 AI 筛选子项（如：只删 30 天前的 .log）", text: $instruction, axis: .vertical)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(2...5)
                        Text(cleanRule.isEmpty
                             ? "当前留空：保存后默认按「整个文件夹」加入清理候选，可直接手动清理。"
                             : "已填写条件：保存后由 AI 在目录直接子项中按条件筛选，保留目录本身。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    LabeledContent("处理方式") {
                        Picker("处理方式", selection: $mode) {
                            ForEach(DeletionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
                    }
                    if mode == .delete {
                        Label("直接删除无法从废纸篓恢复。", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if !error.isEmpty {
                        Text(error).font(.callout).foregroundStyle(.orange)
                    }
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("取消", action: dismissSheet).keyboardShortcut(.cancelAction)
                Button("保存", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(paths.isEmpty || cleanTag.isEmpty || model.isCleaning || model.lockBusy)
            }
        }
        .padding(20)
        .frame(minWidth: 500, idealWidth: 540, minHeight: 340, idealHeight: 400)
        .onAppear {
            guard let first = paths.first else { return }
            let existing = model.customRule(for: first)
            tag = existing?.title ?? (paths.count > 1 ? "自定义清理" : PathUtil.lastComponent(first))
            instruction = existing?.cleanupInstruction ?? ""
            mode = existing?.cleanupMode ?? .trash
        }
    }

    private var cleanTag: String { tag.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanRule: String { instruction.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        let protection = ProtectedPaths(config: AppConfig())
        var changes = [CleanupRule]()
        for path in paths {
            guard let entry = FileStat.lstat(path), entry.isDirectory, !entry.isSymlink,
                  !model.isLocked(path), protection.protectingPath(for: path) == nil else {
                error = "目录不可用或受保护 " + PathUtil.display(path)
                return
            }
            var rule = model.customRule(for: path) ?? CleanupRule(
                id: "custom." + UUID().uuidString.lowercased(), title: cleanTag, ecosystem: "自定义",
                category: .custom, risk: .review, summary: "", recovery: "",
                target: .paths([PathUtil.display(path)]), isCustom: true)
            rule.title = cleanTag
            if cleanRule.isEmpty {
                rule.summary = "整目录清理"
                rule.recovery = "用户自定义整目录清理"
                rule.cleanupInstruction = nil
            } else {
                rule.summary = cleanRule
                rule.recovery = cleanRule
                rule.cleanupInstruction = cleanRule
            }
            rule.cleanupMode = mode
            rule.alwaysDelete = false
            changes.append(rule)
        }
        let ids = Set(changes.map(\.id))
        model.updateConfig {
            $0.customRules.removeAll { ids.contains($0.id) }
            $0.customRules.append(contentsOf: changes)
        }
        guard changes.allSatisfy(model.config.customRules.contains) else { error = "保存失败"; return }
        for rule in changes { model.reevaluate(ruleID: rule.id) }
        dismissSheet()
        model.toast = cleanRule.isEmpty ? "已保存「\(cleanTag)」（默认整目录清理）" : "已保存「\(cleanTag)」"
    }
}

struct ManualCleanupSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var onProceed: (CleanupPlan) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("待清理清单 · \(model.manualCleanupQueue.count) 项")
                    .font(.title3.weight(.semibold))
                Spacer()
                Text("预计 \(Format.bytes(model.manualCleanupTotalBytes))")
                    .font(.headline).monospacedDigit().foregroundStyle(WorkspaceStyle.accent)
            }
            if model.manualCleanupQueue.isEmpty {
                EmptyState(symbol: "tray", title: "待清理清单为空", message: "在磁盘空间页选择目录或文件，点「加入待清理」即可批量收集。")
                    .frame(minHeight: 220)
            } else {
                List {
                    ForEach(model.manualCleanupQueue) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                                .foregroundStyle(DiskStyle.tone(item.name))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                                Text(PathUtil.display(item.path))
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            Text(Format.bytes(item.bytes)).monospacedDigit().foregroundStyle(.secondary)
                            Button {
                                model.removeFromCleanupQueue([item.path])
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }.buttonStyle(.plain).help("移出清单")
                        }
                    }
                }
                .frame(minHeight: 240)
            }
            HStack {
                if !model.manualCleanupQueue.isEmpty {
                    Button("清空清单", role: .destructive) { model.clearCleanupQueue() }
                }
                Spacer()
                Button("继续浏览") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("下一步：确认清理…") {
                    let plan = model.manualCleanupPlan()
                    dismiss()
                    if !plan.items.isEmpty { onProceed(plan) }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(model.manualCleanupQueue.isEmpty || model.isScanning || model.lockBusy)
            }
        }
        .padding(20)
        .frame(minWidth: 560, idealWidth: 640, minHeight: 380, idealHeight: 460)
    }
}
