import MSMCore
import SwiftUI

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedRun: CleanupRunRecord?
    @State private var primaryPaths: [Int64: String] = [:]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("历史").font(.title2.weight(.semibold))
                Spacer()
                Button("导入 LumaSweeper 记录") { model.importLuma() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("清理记录").font(.body.weight(.semibold))
                        if model.runs.isEmpty {
                            Text("还没有清理记录").font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
                        }
                        ForEach(model.runs) { run in
                            Button {
                                selectedRun = run
                            } label: {
                                HStack(spacing: 12) {
                                    Text(Format.dateTime(run.startedAt))
                                        .font(.system(size: 12).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 120, alignment: .leading)
                                    Text(run.title)
                                        .font(.body)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(width: 180, alignment: .leading)
                                    Text(primaryPaths[run.id].map(PathUtil.display) ?? "—")
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if run.failed > 0 { Tag(text: "失败 \(run.failed)", tint: .red) }
                                    if run.isRunning { Tag(text: "进行中", tint: .orange) }
                                    Text(Format.bytes(run.removedBytes))
                                        .font(.body.weight(.semibold).monospacedDigit())
                                        .frame(width: 90, alignment: .trailing)
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("清理后又长回来").font(.body.weight(.semibold))
                        let entries = model.report?.regrowth ?? []
                        if entries.isEmpty {
                            Text("没有记录").font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
                        }
                        ForEach(entries) { entry in
                            HStack(spacing: 12) {
                                Button(PathUtil.display(entry.path)) { model.reveal(inDisk: entry.path) }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.tint)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(width: 220, alignment: .leading)
                                    .contentShape(Rectangle())
                                Text("上次清理 \(Format.relative(entry.lastCleaned))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 170, alignment: .leading)
                                Text("现在 \(Format.bytes(entry.currentBytes))，新长出 \(Format.bytes(entry.regrownBytes))")
                                    .font(.caption)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if let id = versionedRuleID(entry), let rule = model.engine?.rules.rule(id: id) {
                                    Tag(text: "建议改用\(rule.title)的版本保留", tint: .blue)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .sheet(item: $selectedRun) { run in
            RunDetailSheet(run: run)
        }
        .task(id: model.runs.count) {
            let store = model.readerCleanups
            let ids = model.runs.prefix(60).map(\.id)
            let paths = await Task.detached { () -> [Int64: String] in
                guard let store else { return [:] }
                var result: [Int64: String] = [:]
                for id in ids {
                    if let item = (try? store.items(run: id))?.first(where: { $0.status == .succeeded }) {
                        result[id] = item.path
                    }
                }
                return result
            }.value
            primaryPaths = paths
        }
    }

    private func versionedRuleID(_ entry: RegrowthEntry) -> String? {
        for id in entry.ruleIDs {
            if let rule = model.engine?.rules.rule(id: id), case .versioned = rule.target { return id }
        }
        return nil
    }
}

private struct RunDetailSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var run: CleanupRunRecord
    @State private var items: [CleanupItemRecord] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            RunDetail(run: run, items: items)
        }
        .frame(width: 820, height: 560)
        .task {
            guard let store = model.readerCleanups else { return }
            items = await Task.detached { (try? store.items(run: run.id)) ?? [] }.value
        }
    }
}

struct RunDetail: View {
    @Environment(AppModel.self) private var model
    var run: CleanupRunRecord
    var items: [CleanupItemRecord]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(run.title).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 12) {
                StatTile(title: "目标路径", value: "\(Format.bytes(run.measuredBefore)) → \(Format.bytes(run.measuredAfter))", detail: "移除 \(Format.bytes(run.removedBytes))")
                if run.isRunning {
                    StatTile(title: "状态", value: "进行中", detail: "", tint: .orange)
                } else if run.volumeFreeBefore > 0 {
                    StatTile(title: "卷可用空间", value: Format.delta(run.volumeGain), detail: "\(Format.bytes(run.volumeFreeBefore)) → \(Format.bytes(run.volumeFreeAfter))\(run.deletionMode == "trash" ? "；移入废纸篓的部分清空后才释放" : "")")
                }
                StatTile(title: "结果", value: "\(run.succeeded) / \(run.failed) / \(run.skipped)", detail: "成功 / 失败 / 跳过")
            }
            if let before = run.sessionBefore.flatMap({ id in model.sessions.first { $0.id == id } }),
               let after = run.sessionAfter.flatMap({ id in model.sessions.first { $0.id == id } }) {
                Text("清理前快照 #\(before.id) \(Format.bytes(before.totalBytes)) → 清理后快照 #\(after.id) \(Format.bytes(after.totalBytes))（\(Format.delta(after.totalBytes - before.totalBytes))）")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Table(items) {
                TableColumn("结果") { Tag(text: $0.status.title, tint: $0.status == .succeeded ? .green : ($0.status == .failed ? .red : .secondary)) }.width(44)
                TableColumn("路径") { item in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(PathUtil.display(item.path)).lineLimit(1).truncationMode(.middle)
                        if let message = item.message {
                            Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                        }
                    }
                }
                TableColumn("清理前") { Text(Format.bytes($0.bytesBefore)).monospacedDigit() }.width(76)
                TableColumn("清理后") { Text(Format.bytes($0.bytesAfter)).monospacedDigit() }.width(76)
                TableColumn("方式") { Text($0.kind == "path" ? $0.action : $0.kind).font(.caption).foregroundStyle(.secondary) }.width(90)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
