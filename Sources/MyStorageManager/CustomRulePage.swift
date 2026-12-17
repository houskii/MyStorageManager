import MSMCore
import SwiftUI

struct CustomRulePage: View {
    @Environment(AppModel.self) private var model
    let paths: [String]
    @State private var tag = ""
    @State private var instruction = ""
    @State private var mode: DeletionMode = .trash
    @State private var error = ""

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.custom) {
                Button("取消") { model.goBack() }
                Button("保存规则", action: save).buttonStyle(.borderedProminent)
                    .disabled(paths.isEmpty || cleanTag.isEmpty || cleanRule.isEmpty || model.isCleaning || model.lockBusy)
            }
            ScrollView {
                VStack(spacing: 16) {
                    WorkspaceCard("清理范围") {
                        ForEach(paths, id: \.self) { path in
                            Label(PathUtil.display(path), systemImage: "folder.fill").lineLimit(2).textSelection(.enabled)
                        }
                        Text("AI 只在这些目录的直接子项中选择。保留当前目录，不读取文件内容。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    WorkspaceCard("清理规则") {
                        LabeledContent("标签") {
                            TextField("例如 构建日志", text: $tag).frame(maxWidth: 320)
                        }
                        TextField("例如 只清理 30 天前的 .log 文件，保留最近的三份", text: $instruction, axis: .vertical)
                            .textFieldStyle(.roundedBorder).lineLimit(3...6)
                        Picker("处理方式", selection: $mode) {
                            ForEach(DeletionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented)
                        if mode == .delete {
                            Label("直接删除无法从废纸篓恢复。", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        Text("保存后在「清理候选」中勾选并运行。处理方式以这里的选择为准。")
                            .foregroundStyle(.secondary).font(.callout)
                        if !error.isEmpty { Text(error).foregroundStyle(.orange) }
                    }
                }.frame(maxWidth: 720).padding(24)
            }
        }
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
            rule.summary = cleanRule
            rule.recovery = cleanRule
            rule.cleanupMode = mode
            rule.cleanupInstruction = cleanRule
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
        model.goBack()
        model.toast = "已保存「\(cleanTag)」"
    }
}
