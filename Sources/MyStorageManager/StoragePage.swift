import MSMCore
import SwiftUI

struct StoragePage: View {
    @Environment(AppModel.self) private var model
    @SceneStorage("settingsTab") private var settingsTab = SettingsTab.general
    @State private var warning: String?
    @State private var coverage: SnapshotCoverage?
    @State private var pending: String?
    @State private var loading = true
    private var busy: Bool { model.isScanning || model.isCleaning || model.deletingSnapshots }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.storage) {
                Button("命令行对比") { model.navigate(page: .cli) }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                Button("返回磁盘") { model.navigate(page: .disk) }
                    .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
            }
            ScrollView {
                HStack(alignment: .top, spacing: 18) {
                    VStack(spacing: 16) {
                        WorkspaceCard("快照与缓存") { SnapshotStorageView(detailed: true) }
                        WorkspaceCard("扫描状态") { status }
                        if !model.noticeHistory.isEmpty {
                            WorkspaceCard("最近事件与错误记录") { noticeHistoryList }
                        }
                    }
                    VStack(spacing: 16) {
                        WorkspaceCard("收录范围") {
                            if let warning {
                                Text(warning).foregroundStyle(.orange)
                            } else if loading {
                                ProgressView().controlSize(.small)
                            } else if model.latestSession == nil {
                                Text("首次扫描后显示快照的收录范围。").foregroundStyle(.secondary)
                            } else if let coverage {
                                Text("深层目录 ≥ \(Format.bytes(coverage.directoryMinBytes)) · 大文件 ≥ \(Format.bytes(coverage.fileMinBytes))")
                                Text("最近快照完整索引 \(coverage.fullIndexPaths.count) 个目录").foregroundStyle(.secondary)
                            } else { Text("旧快照只收录目录，无法追溯单文件。").foregroundStyle(.secondary) }
                            Button("调整扫描范围") {
                                settingsTab = .scan
                                model.navigate(page: .settings)
                            }
                        }
                        SnapshotManager()
                    }
                }.padding(22)
            }
        }.task(id: "\(busy)-\(model.snapshotRevision)") {
            guard let store = model.readerSessions else {
                warning = "无法读取快照信息"
                return
            }
            guard !busy else { return }
            loading = true
            coverage = nil
            let root = model.primaryRoot ?? model.config.scanRoots.first ?? "/"
            let id = model.latestSession?.id
            do {
                let result = try await Task.detached(priority: .utility) {
                    try (store.pendingCalibration(root: root), id.flatMap { try store.coverage(of: $0) })
                }.value
                guard !Task.isCancelled else { return }
                (pending, coverage) = result
                warning = nil
            } catch {
                guard !Task.isCancelled else { return }
                warning = error.localizedDescription
            }
            loading = false
        }
    }

    @ViewBuilder private var status: some View {
        if model.isScanning {
            ProgressView(model.scanProgress?.phase ?? "扫描中")
        } else if let pending {
            Label("待校准 · " + pending, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Text("仍显示最近有效快照。重新扫描将继续校准。")
        } else if let last = model.lastOutcome {
            Text((last.mode == .full ? "全量扫描" : "增量更新") + " · " + Format.duration(last.duration))
            Text(last.reason).foregroundStyle(.secondary)
            Text("重读 \(last.directoriesRead) 个目录 · 递归扫描 \(last.recursiveScans ?? 0) 处")
            if !last.slowestSubtrees.isEmpty {
                DisclosureGroup("耗时最长的递归任务") {
                    ForEach(last.slowestSubtrees, id: \.path) { item in
                        HStack {
                            Text(item.reason)
                            Text(verbatim: PathUtil.display(item.path)).lineLimit(1).truncationMode(.middle).help(item.path)
                            Spacer()
                            Text(Format.duration(item.seconds)).monospacedDigit()
                        }.font(.callout)
                    }
                }
            }
            if let ratio = last.directoryCoverage {
                Text("已知目录覆盖率 " + ratio.formatted(.percent.precision(.fractionLength(1))))
            }
            if !last.deferred.isEmpty {
                Text("本次有 \(last.deferred.count) 个超大目录在冷却期内沿用缓存，快照已正常更新").foregroundStyle(.orange)
            }
        } else if let latest = model.latestSession {
            Text("最近更新 · " + Format.dateTime(latest.finishedAt))
            if let note = latest.note { Text(note).foregroundStyle(.secondary) }
        } else {
            Text(model.roots.isEmpty ? "首次扫描会建立完整的目录缓存。" : "已保留目录缓存，下次扫描将建立新快照。").foregroundStyle(.secondary)
        }
        Divider()
        HStack {
            Text(model.config.patrol.scheduleLabel)
            Spacer()
            Button("配置") { model.navigate(page: .patrol) }
                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
            if model.isScanning {
                Button(model.isCancellingScan ? "停止中…" : "暂停/取消") { model.cancelScan() }
                    .disabled(model.isCancellingScan)
                    .buttonStyle(GlassButtonStyle(tone: .destructive, compact: true))
            } else {
                Button(pending == nil ? "增量刷新" : "继续校准") { model.scan() }
                    .disabled(busy)
                    .buttonStyle(GlassButtonStyle(tone: pending == nil ? .accent : .amber, compact: true))
            }
        }
    }

    private var noticeHistoryList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.noticeHistory.prefix(10)) { item in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: item.severity == .actionable || item.severity == .blocking
                          ? "exclamationmark.triangle.fill"
                          : (item.isPositive ? "checkmark.circle.fill" : "info.circle.fill"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            item.severity == .actionable || item.severity == .blocking ? Color.orange
                            : (item.isPositive ? Color.green : Color.cyan)
                        )
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(item.title)
                                .font(.system(size: 12, weight: .medium))
                            Spacer()
                            Text(Format.relative(item.timestamp))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if let detail = item.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if item.id != model.noticeHistory.prefix(10).last?.id {
                    Divider()
                }
            }
        }
    }
}

/// 设置与详情共用同一统计口径，重读时保留上一次结果直到新数据就绪。
struct SnapshotStorageView: View {
    @Environment(AppModel.self) private var model
    let detailed: Bool
    @State private var report: StorageUsageReport?
    @State private var error: String?

    private var busy: Bool { model.isScanning || model.isCleaning || model.deletingSnapshots }
    private typealias Category = StorageUsageReport.Category

    private func color(_ category: Category) -> Color {
        switch category {
        case .snapshot: .purple
        case .paths: .blue
        case .cache: WorkspaceStyle.accent
        case .cleanup: .orange
        case .free: .gray
        case .other: .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let report {
                summary(report)
                if detailed { breakdown(report) }
                if busy { Text("扫描或清理完成后更新占用。").font(.callout).foregroundStyle(.secondary) }
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if busy {
                Text("扫描或清理完成后统计占用。").foregroundStyle(.secondary)
            } else {
                ProgressView("正在统计快照占用…").controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: "\(busy)-\(model.snapshotRevision)") {
            guard !busy else { return }
            guard let paths = model.engine?.paths else {
                error = "无法读取本地数据库"
                return
            }
            do {
                // dbstat 可能遍历大量页面，用独立连接避免占住界面的查询锁。
                let usage = try await Task.detached(priority: .utility) {
                    try SessionStore(store: Store(paths: paths)).storageUsageReport()
                }.value
                guard !Task.isCancelled else { return }
                report = usage
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                report = nil
                self.error = "无法统计快照占用：\(error.localizedDescription)"
            }
        }
    }

    @ViewBuilder private func summary(_ usage: StorageUsageReport) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            metric("快照占用（含共享路径与索引）", value: usage.snapshotBytes, accent: true)
            Spacer()
            Text("\(usage.snapshotCount) 份快照")
                .font(.headline).monospacedDigit()
                .foregroundStyle(WorkspaceStyle.accent)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(WorkspaceStyle.accent.opacity(0.1), in: Capsule())
            if !detailed {
                Spacer()
                metric("数据库磁盘占用", value: usage.diskBytes)
            }
        }
        if usage.snapshotCount == 0 {
            Text("当前没有快照。上方占用包括空表和索引，已释放的数据库页可再次使用。")
                .font(.callout).foregroundStyle(.secondary)
        } else if usage.snapshotBytes == nil {
            Text("无法分别统计快照、共享路径和缓存的大小。").font(.callout).foregroundStyle(.secondary)
        } else if !detailed {
            HStack(spacing: 20) {
                category(.snapshot, usage: usage)
                Divider().frame(height: 16)
                category(.paths, usage: usage)
                Divider().frame(height: 16)
                category(.cache, usage: usage)
            }
        }
        if !detailed {
            Button("管理快照") { model.navigate(page: .storage) }.buttonStyle(.link)
            Text("快照只保存扫描结果，不复制文件。分项按数据库页统计，磁盘占用还包括日志和共享内存文件。")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func metric(_ title: String, value: Int64?, accent: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout).foregroundStyle(.secondary)
            Text(value.map(Format.bytes) ?? "暂不可用")
                .font(.system(size: 25, weight: .bold, design: .rounded))
                .foregroundStyle(accent ? WorkspaceStyle.accent : Color.primary)
                .monospacedDigit()
        }
    }

    @ViewBuilder private func breakdown(_ usage: StorageUsageReport) -> some View {
        Divider()
        LabeledContent("数据库磁盘占用", value: usage.diskBytes.map(Format.bytes) ?? "暂不可用").font(.headline)
        VStack(spacing: 7) {
            LabeledContent("主文件", value: usage.mainBytes.map(Format.bytes) ?? "暂不可用")
            LabeledContent("写入日志", value: usage.logBytes.map(Format.bytes) ?? "暂不可用")
            LabeledContent("共享内存文件", value: usage.sharedMemoryBytes.map(Format.bytes) ?? "暂不可用")
        }.monospacedDigit()
        Divider()
        LabeledContent("主库逻辑大小", value: Format.bytes(usage.logicalBytes)).font(.headline)
        if usage.snapshotBytes != nil {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(Category.allCases, id: \.self) { group in
                        if let size = usage.pageBytes[group], usage.logicalBytes > 0 {
                            color(group).frame(width: geo.size.width * CGFloat(size) / CGFloat(usage.logicalBytes))
                        }
                    }
                }
            }.frame(height: 9).clipShape(Capsule())
            VStack(spacing: 7) {
                ForEach(Category.allCases, id: \.self) { group in
                    category(group, usage: usage)
                }
            }
        }
        Text("分项按数据库页统计，含还没写回主文件的内容。所有快照共用的路径只算一次。")
            .font(.callout).foregroundStyle(.secondary)
    }

    private func category(_ group: Category, usage: StorageUsageReport) -> some View {
        HStack(spacing: 6) {
            Circle().fill(color(group)).frame(width: 8, height: 8)
            Text(group.rawValue).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(usage.pageBytes[group].map(Format.bytes) ?? "暂不可用").monospacedDigit()
        }
    }
}

private struct SnapshotManager: View {
    @Environment(AppModel.self) private var model
    @State private var pending: SnapshotRemoval?
    private var busy: Bool { model.isScanning || model.isCleaning || model.deletingSnapshots }

    var body: some View {
        WorkspaceCard("") {
            HStack {
                Text("全部快照 · \(model.sessions.count)").font(.title3.bold())
                Spacer()
                if model.deletingSnapshots {
                    ProgressView().controlSize(.small)
                } else {
                    Button("清空全部", role: .destructive) { pending = .all(model.sessions) }
                        .disabled(busy || model.sessions.isEmpty)
                }
            }
            if let error = model.removalError { Text(error).foregroundStyle(.orange) }
            if model.sessions.isEmpty {
                Text("暂无快照").foregroundStyle(.secondary)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(model.sessions) { session in
                        Divider()
                        HStack(spacing: 12) {
                            Button { open(session) } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("#\(session.id)   " + Format.dateTime(session.finishedAt)).fontWeight(.medium)
                                        Text(PathUtil.display(session.root) + " · " + (session.scheduled ? "定时 · " : "") +
                                             (session.mode == "full" ? "全量" : "增量") + " · " + Format.duration(session.finishedAt.timeIntervalSince(session.startedAt)))
                                            .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(Format.bytes(session.totalBytes)).monospacedDigit().help("扫描到的文件总量")
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }.contentShape(Rectangle())
                            }.buttonStyle(.plain).help(session.note ?? "打开快照")
                            Button(role: .destructive) { pending = .one(session) } label: {
                                Image(systemName: "trash").frame(width: 24, height: 28).contentShape(Rectangle())
                            }.buttonStyle(.borderless).help("删除快照 #\(session.id)")
                        }.padding(.vertical, 9).disabled(busy)
                    }
                }
                Text("近 14 天全部保留，之后每天一份，180 天后每周一份。自动清理会保留清理记录引用的快照。")
                    .foregroundStyle(.secondary).font(.callout)
            }
        }
        .alert(title, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { request in
            Button("取消", role: .cancel) {}
            Button("确认删除", role: .destructive) { model.removeSnapshots(request) }
        } message: { request in
            Text(details(request) + "\n删除后无法恢复，相关快照对比将失效。文件、目录缓存和清理记录都会保留。")
        }
    }

    private var title: String {
        switch pending {
        case .one(let session): "删除快照 #\(session.id)？"
        case .all(let list): "清空全部 \(list.count) 份快照？"
        case nil: ""
        }
    }

    private func details(_ request: SnapshotRemoval) -> String {
        switch request {
        case .one(let session): PathUtil.display(session.root) + " · " + Format.dateTime(session.finishedAt)
        case .all: "将删除所有扫描范围的快照，包括清理记录引用的快照。"
        }
    }

    private func open(_ session: ScanSession) {
        model.navigate(page: .disk, path: session.root)
        let previous = model.sessions.first { $0.root == session.root && $0.finishedAt < session.finishedAt }
        model.diffState.comparing = previous != nil
        model.diffState.toID = session.id
        model.diffState.fromID = previous?.id
    }
}
