import MSMCore
import SwiftUI

/// 清理前的二次确认：逐项列出路径、预计大小、理由与风险。
struct PlanConfirmSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var plan: CleanupPlan
    @State private var mode: DeletionMode = .trash

    private var sortedItems: [PlanItem] {
        plan.items.sorted { lhs, rhs in
            let left = lhs.risk == .risky ? 0 : 1
            let right = rhs.risk == .risky ? 0 : 1
            return left < right
        }
    }

    private var groups: [(title: String, items: [PlanItem])] {
        var order: [String] = []
        var grouped: [String: [PlanItem]] = [:]
        for item in sortedItems {
            let title = groupTitle(item)
            if grouped[title] == nil { order.append(title) }
            grouped[title, default: []].append(item)
        }
        return order.map { ($0, grouped[$0] ?? []) }
    }

    private func groupTitle(_ item: PlanItem) -> String {
        if item.reason.hasPrefix("AI 分析") { return "AI 建议" }
        if let ruleID = item.ruleID {
            return model.engine?.rules.rule(id: ruleID)?.title ?? ruleID
        }
        return "手动"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("确认清理 \(plan.items.count) 项 · 预计释放 \(Format.bytes(plan.estimatedBytes))").font(.title3.weight(.semibold))
            List {
                ForEach(groups, id: \.title) { group in
                    Section(group.title) {
                        ForEach(group.items) { item in
                            HStack(alignment: .top) {
                                Tag(text: item.risk.title, tint: item.risk.tint)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).lineLimit(1).truncationMode(.middle)
                                    Text(PathUtil.display(item.action.primaryPath))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(item.reason)
                                        .font(.caption)
                                        .foregroundStyle(item.risk == .risky ? Color.red : Color.secondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Text(Format.bytes(item.estimatedBytes)).monospacedDigit()
                            }
                        }
                    }
                }
            }
            .frame(minHeight: 220)
            HStack {
                GlassSegmentedControl(
                    selection: $mode,
                    items: DeletionMode.allCases.map { .init(value: $0, title: $0.title) }
                )
                if mode == .trash {
                    Text("移入废纸篓不会立即释放空间").font(.caption).foregroundStyle(.orange)
                } else {
                    Text("直接删除不可恢复").font(.caption).foregroundStyle(.red)
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                    .keyboardShortcut(.cancelAction)
                Button(model.isCleaning ? "加入清理队列" : "确认清理") {
                    model.execute(plan, mode: mode)
                    dismiss()
                }
                .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(minWidth: 680, idealWidth: 760, minHeight: 480, idealHeight: 600)
        .onAppear { mode = model.deletionMode() }
    }
}
