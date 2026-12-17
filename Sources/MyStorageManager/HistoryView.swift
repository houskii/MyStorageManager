import MSMCore
import SwiftUI

private struct HabitReport: Decodable {
    struct Row: Decodable {
        let path: String
        let count: Int
        let removedBytes: Int64
        let lastAt: Date
        let runs: [Int64]
    }

    let items: [Row]
    let warnings: [String]

    static func load(engine: Engine) throws -> HabitReport {
        let json = try SnapshotCLI.run(["habits", "--json"], engine: engine)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Self.self, from: Data(json.utf8))
    }
}

struct HistoryView: View {
    @Environment(AppModel.self) private var model
    @State private var habits: HabitReport?
    @State private var error: String?
    @State private var expanded = Set<Int64>()
    @State private var habitLimit = 10
    @State private var runLimit = 6
    @State private var sessionLimit = 3
    @State private var showCLI = false

    private var latest: CleanupRunRecord? {
        model.runs.filter { !$0.isRunning }.max {
            ($0.finishedAt ?? .distantPast, $0.id) < ($1.finishedAt ?? .distantPast, $1.id)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                WorkspaceHeader(.history) {
                    Button("按时间对比") {
                        model.diffState.comparing = true
                        model.navigate(page: .disk)
                    }
                    Button("查看最近清理") {
                        guard let latest, let index = model.runs.firstIndex(of: latest) else { return }
                        runLimit = max(runLimit, index + 1)
                        expanded.insert(latest.id)
                        Task { @MainActor in
                            await Task.yield()
                            withAnimation { proxy.scrollTo(latest.id, anchor: .top) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(latest == nil)
                }
                GeometryReader { geometry in
                    ScrollView {
                        let width = geometry.size.width
                        if width >= 790 {
                            HStack(alignment: .top, spacing: 18) {
                                habitsColumn.frame(width: (width - 66) * 0.545)
                                recordsColumn
                            }
                            .padding(24)
                        } else {
                            VStack(spacing: 16) {
                                habitsColumn
                                recordsColumn
                            }
                            .padding(16)
                        }
                    }
                }
            }
        }
        .background(WorkspaceStyle.canvas)
        .onChange(of: latest?.id, initial: true) { _, id in
            if let id { expanded.insert(id) }
        }
        .task(id: model.runs) {
            guard let engine = model.engine else { return }
            error = nil
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try HabitReport.load(engine: engine)
                }.value
                guard !Task.isCancelled else { return }
                habits = report
            } catch {
                guard !Task.isCancelled else { return }
                habits = nil
                self.error = error.localizedDescription
            }
        }
    }

    private var habitsColumn: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let top = habits?.items.first {
                VStack(alignment: .leading, spacing: 7) {
                    Text("最常清理的目录").font(.callout).foregroundStyle(.secondary)
                    pathButton(top.path).font(.title2.bold())
                    Text("\(top.count) 次　·　累计移除 \(Format.bytes(top.removedBytes))")
                        .font(.body.weight(.semibold)).monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .background(
                    LinearGradient(colors: [WorkspaceStyle.accent.opacity(0.11), Color.blue.opacity(0.07)],
                                   startPoint: .leading, endPoint: .trailing),
                    in: RoundedRectangle(cornerRadius: 13)
                )
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(WorkspaceStyle.accent.opacity(0.2)))
            }
            WorkspaceCard("") {
                HStack {
                    Text("清理习惯").font(.title3.bold())
                    Spacer()
                    Button(showCLI ? "收起明细" : "CLI 明细") { showCLI.toggle() }
                }
                if showCLI {
                    HStack {
                        Text("msm habits --json").font(.callout.monospaced()).textSelection(.enabled)
                        Spacer()
                        Button("复制命令") { model.copy("msm habits --json") }
                    }
                }
                if let habits {
                    if habits.items.isEmpty {
                        Text("还没有成功移除且有实测数据的清理记录。").foregroundStyle(.secondary)
                    } else {
                        VStack(spacing: 0) {
                            habitLine("清理次数", "累计移除", "最近一次") { Text("目录") }
                                .historyHeading()
                            ForEach(habits.items.prefix(habitLimit), id: \.path) { row in
                                habitLine("\(row.count)", Format.bytes(row.removedBytes), String(Format.dateTime(row.lastAt).dropFirst(5).prefix(5))) {
                                    pathButton(row.path)
                                }
                                if showCLI {
                                    Text("最近一次 \(Format.dateTime(row.lastAt)) · 批次 " + row.runs.map { "#\($0)" }.joined(separator: "、"))
                                        .font(.caption).foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(8).textSelection(.enabled)
                                }
                            }
                        }
                        more(habits.items.count, limit: $habitLimit)
                    }
                    ForEach(habits.warnings, id: \.self) { warning in
                        Text(warning == "unknown_type" ? "未记录文件或目录类型的旧项目不计入习惯。" :
                                warning == "missing_measurement" ? "缺少实测数据的导入记录不计入习惯。" : warning)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else if let error {
                    Text("读取清理习惯失败，\(error)").foregroundStyle(.orange)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text("同一目录在一次清理中只记一次。文件归入父目录，移除量不等于卷可用空间增量。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let entries = model.report?.regrowth, !entries.isEmpty {
                WorkspaceCard("清理后又长回来") {
                    ForEach(entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            pathButton(entry.path)
                            Text("上次清理 \(Format.relative(entry.lastCleaned)) · 现在 \(Format.bytes(entry.currentBytes)) · 新增 \(Format.bytes(entry.regrownBytes))")
                                .font(.callout).foregroundStyle(.secondary)
                            if let rule = entry.ruleIDs.compactMap({ model.engine?.rules.rule(id: $0) }).first(where: {
                                if case .versioned = $0.target { return true }
                                return false
                            }) {
                                Text("建议改用\(rule.title)的版本保留").font(.caption).foregroundStyle(WorkspaceStyle.accent)
                            }
                        }
                    }
                }
            }
        }
    }

    private func pathButton(_ path: String) -> some View {
        Button { model.reveal(inDisk: path) } label: {
            Text(PathUtil.display(path)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("在磁盘中查看 \(path)")
        .contextMenu { Button("复制路径") { model.copy(path) } }
    }

    private func habitLine(_ count: String, _ size: String, _ recent: String, @ViewBuilder path: () -> some View) -> some View {
        HStack(spacing: 8) {
            path().frame(maxWidth: .infinity, alignment: .leading)
            Text(count).frame(width: 52, alignment: .trailing)
            Text(size).frame(width: 70, alignment: .trailing)
            Text(recent).frame(width: 52, alignment: .trailing)
        }
        .historyLine()
    }

    private var recordsColumn: some View {
        VStack(spacing: 18) {
            WorkspaceCard("") {
                HStack {
                    Text("清理记录").font(.title3.bold())
                    Spacer()
                    Menu {
                        Button("导入 LumaSweeper 记录") { model.importLuma() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }.menuStyle(.borderlessButton).fixedSize().help("导入清理记录")
                }
                if model.runs.isEmpty {
                    Text("还没有清理记录").foregroundStyle(.secondary)
                }
                VStack(spacing: 0) {
                    ForEach(model.runs.prefix(runLimit)) { run in
                        runRow(run).id(run.id)
                        Divider()
                    }
                }
                more(model.runs.count, limit: $runLimit)
            }
            WorkspaceCard("扫描时间线") {
                if model.sessions.isEmpty {
                    Text("还没有扫描快照").foregroundStyle(.secondary)
                }
                VStack(spacing: 0) {
                    ForEach(model.sessions.prefix(sessionLimit)) { session in
                        HStack {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(session.note ?? (session.mode == "full" ? "全量扫描" : "增量扫描"))
                                    .font(.body.weight(.semibold)).lineLimit(1)
                                Text("\(Format.dateTime(session.finishedAt)) · \(PathUtil.display(session.root))")
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Button {
                                model.diffState.fromID = model.sessions.first {
                                    $0.root == session.root && $0.finishedAt < session.finishedAt
                                }?.id
                                model.diffState.toID = session.id
                                model.diffState.comparing = true
                                model.navigate(page: .disk, path: session.root)
                            } label: {
                                Image(systemName: "clock")
                            }
                            .buttonStyle(.plain).help("以快照 #\(session.id) 为终点查看对比")
                        }
                        .help("快照 #\(session.id) · \(Format.bytes(session.totalBytes)) · \(session.root)")
                        .padding(.vertical, 12)
                        Divider()
                    }
                }
                more(model.sessions.count, limit: $sessionLimit)
            }
        }
    }

    private func more(_ count: Int, limit: Binding<Int>) -> some View {
        Group {
            if count > limit.wrappedValue {
                Button("显示更多（还剩 \(count - limit.wrappedValue) 条）") { limit.wrappedValue += 20 }
                    .buttonStyle(.link).font(.callout)
            }
        }
    }

    private func runRow(_ run: CleanupRunRecord) -> some View {
        let open = expanded.contains(run.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if open { expanded.remove(run.id) } else { expanded.insert(run.id) }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: open ? "arrowtriangle.down.fill" : "arrowtriangle.right.fill")
                        .font(.system(size: 8))
                    Text("#\(run.id)")
                    Text(Format.dateTime(run.startedAt).dropFirst(5))
                    if run.isRunning {
                        Text("进行中")
                    } else {
                        Text("·  \(run.succeeded + run.failed + run.skipped) 项")
                    }
                    Spacer(minLength: 0)
                    if run.failed > 0 { Text("失败 \(run.failed)").foregroundStyle(.red) }
                }
                .font(.callout.monospacedDigit())
                .foregroundStyle(WorkspaceStyle.accent)
                .padding(.vertical, 13).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(run.title)
            .accessibilityValue(open ? "已展开" : "已收起")
            if open { InlineRunDetail(run: run).padding(.bottom, 12) }
        }
    }
}

private extension View {
    func historyLine() -> some View {
        font(.callout.monospacedDigit()).lineLimit(1)
            .padding(.horizontal, 8).frame(minHeight: 40)
            .overlay(alignment: .bottom) { Divider() }
    }

    func historyHeading() -> some View {
        foregroundStyle(.secondary).background(WorkspaceStyle.accent.opacity(0.045))
    }
}

private struct InlineRunDetail: View {
    @Environment(AppModel.self) private var model
    let run: CleanupRunRecord
    @State private var items: [CleanupItemRecord]?
    @State private var error: String?
    @State private var showMeasurements = false
    @State private var limit = 20

    private var imported: Bool { run.source != "msm" }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let items {
                if items.isEmpty {
                    Text(run.isRunning ? "等待清理结果…" : "没有清理项").foregroundStyle(.secondary)
                } else {
                    line("清理项", "记录", "类型", "移除量").historyHeading()
                    ForEach(items.prefix(limit)) { item in
                        itemRow(item)
                    }
                    if limit < items.count {
                        Button("显示更多清理项（还剩 \(items.count - limit) 项）") { limit += 50 }
                            .buttonStyle(.link).padding(.vertical, 8)
                    }
                }
                DisclosureGroup("批次详情 · \(run.title)", isExpanded: $showMeasurements) {
                    measurements
                }
                .font(.callout)
                .padding(.top, 10)
            } else if let error {
                Text(error).foregroundStyle(.orange)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: run) {
            guard let store = model.readerCleanups else { error = "无法打开清理记录"; return }
            let id = run.id
            items = nil
            error = nil
            do {
                let records = try await Task.detached(priority: .userInitiated) {
                    try store.items(run: id).sorted {
                        if $0.removedBytes != $1.removedBytes { return $0.removedBytes > $1.removedBytes }
                        return $0.path < $1.path
                    }
                }.value
                guard !Task.isCancelled else { return }
                items = records
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func line(_ path: String, _ record: String, _ type: String, _ size: String) -> some View {
        HStack(spacing: 5) {
            Text(path).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            Text(record).frame(minWidth: 32, alignment: .trailing)
            Text(type).frame(width: 30, alignment: .trailing)
            Text(size).frame(width: 68, alignment: .trailing)
        }
        .historyLine()
    }

    private func itemRow(_ item: CleanupItemRecord) -> some View {
        let type: String = switch item.type ?? item.kind {
        case "file": "文件"
        case "dir", "path-group": "目录"
        case "command": "命令"
        default: item.kind.hasPrefix("git.") ? "目录" : "未知"
        }
        let size = item.status != .succeeded ? item.status.title : imported ? "缺少后测" : Format.bytes(item.removedBytes)
        return VStack(alignment: .leading, spacing: 4) {
            line(PathUtil.display(item.path), "#\(item.run)", type, size)
                .foregroundStyle(item.status == .failed ? Color.red : Color.primary)
                .help(item.path)
                .contextMenu {
                    Button("复制路径") { model.copy(item.path) }
                    if item.path.hasPrefix("/") {
                        Button("在磁盘中查看") { model.reveal(inDisk: item.path) }
                    }
                }
            if showMeasurements {
                Text(item.path).textSelection(.enabled)
                let measurement = item.status == .skipped ? "未测量" :
                    "\(Format.bytes(item.bytesBefore)) → \(imported ? "未测量" : Format.bytes(item.bytesAfter))"
                Text("\(item.status.title) · \(item.action) · \(item.ruleID ?? item.kind) · \(measurement)")
                    .foregroundStyle(.secondary)
            }
            if let message = item.message, !message.isEmpty {
                Text(message).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .font(.caption)
    }

    private var measurements: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("\(run.source) · \(Format.dateTime(run.startedAt))")
            if imported {
                Text("导入记录缺少清理后测量，未计入清理习惯。")
            } else if !run.isRunning {
                Text("目标路径 \(Format.bytes(run.measuredBefore)) → \(Format.bytes(run.measuredAfter)) · 移除 \(Format.bytes(run.removedBytes))")
                if run.volumeFreeBefore > 0 {
                    Text("卷可用空间 \(Format.delta(run.volumeGain))（\(Format.bytes(run.volumeFreeBefore)) → \(Format.bytes(run.volumeFreeAfter))）")
                }
                if run.deletionMode == "trash" { Text("移入废纸篓的部分清空后才释放。") }
            }
            Text("成功 \(run.succeeded) · 失败 \(run.failed) · 跳过 \(run.skipped)")
            if let before = model.sessions.first(where: { $0.id == run.sessionBefore }),
               let after = model.sessions.first(where: { $0.id == run.sessionAfter }) {
                Text("快照 #\(before.id) \(Format.bytes(before.totalBytes)) → #\(after.id) \(Format.bytes(after.totalBytes))（\(Format.delta(after.totalBytes - before.totalBytes))）")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 5)
        .foregroundStyle(.secondary)
    }
}
