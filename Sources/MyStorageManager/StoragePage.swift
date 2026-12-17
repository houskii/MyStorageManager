import MSMCore
import SwiftUI

struct StoragePage: View {
    @Environment(AppModel.self) private var model
    @State private var sizes: [String:Int64] = [:]
    @State private var warning: String?
    @State private var coverage: SnapshotCoverage?
    @State private var pending: String?
    @State private var loading = true
    private var sessions: [ScanSession] { model.sessions.filter { $0.root == model.primaryRoot } }
    private let groups = ["目录与大文件缓存","快照数据","共享路径与索引","清理记录","空闲页","其他"]
    private let colors: [Color] = [.indigo, .purple, .blue, .orange, .gray, .secondary]

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeader(.storage) {
                Button("命令行对比") { model.navigate(page: .cli) }
                Button("返回磁盘") { model.navigate(page: .disk) }.buttonStyle(.borderedProminent)
            }
            ScrollView {
                HStack(alignment: .top, spacing: 18) {
                    VStack(spacing: 16) {
                        WorkspaceCard("扫描状态") { status }
                        WorkspaceCard("快照与缓存") { breakdown }
                    }
                    VStack(spacing: 16) {
                        WorkspaceCard("收录范围") {
                            if let coverage {
                                Text("深层目录 ≥ \(Format.bytes(coverage.directoryMinBytes)) · 大文件 ≥ \(Format.bytes(coverage.fileMinBytes))")
                                Text("最近快照完整索引 \(coverage.fullIndexPaths.count) 个目录").foregroundStyle(.secondary)
                            } else { Text("旧快照只收录目录，无法追溯单文件。").foregroundStyle(.secondary) }
                            Button("调整扫描范围") { model.navigate(page: .settings) }
                        }
                        WorkspaceCard("近期快照 · " + PathUtil.display(model.primaryRoot ?? "/")) {
                            if sessions.isEmpty { Text("尚无快照").foregroundStyle(.secondary) }
                            ForEach(sessions.prefix(20)) { session in
                                Button {
                                    model.navigate(page: .disk, path: session.root)
                                    model.diffState.comparing = true
                                    model.diffState.toID = session.id
                                    model.diffState.fromID = sessions.first { $0.finishedAt < session.finishedAt }?.id
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text("#\(session.id)   " + Format.dateTime(session.finishedAt)).fontWeight(.medium)
                                            Text((session.scheduled ? "定时 · " : "") + (session.mode == "full" ? "全量" : "增量") + " · 读取 \(session.directoriesRead) 个目录 · " + Format.duration(session.finishedAt.timeIntervalSince(session.startedAt)))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Text(Format.bytes(session.totalBytes)).monospacedDigit().bold()
                                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).help(session.note ?? "打开快照")
                                Divider()
                            }
                            Text("近 14 天全部保留，之后每天一份，180 天后每周一份。清理记录引用的快照额外保留。")
                                .foregroundStyle(.secondary).font(.callout)
                        }
                    }
                }.padding(22)
            }
        }.task(id: model.isScanning) {
            guard let engine = model.engine, !model.isScanning else { return }
            loading = true
            let root = model.primaryRoot ?? model.config.scanRoots.first ?? "/"
            let id = model.latestSession?.id
            do {
                let result = try await Task.detached(priority: .utility) {
                    let store = SessionStore(store: try Store(paths: engine.paths))
                    return try (store.pendingCalibration(root: root), id.flatMap { try store.coverage(of: $0) }, store.storageUsage())
                }.value
                guard !Task.isCancelled else { return }
                (pending,coverage,sizes) = result
                warning = nil
            } catch { warning = error.localizedDescription }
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
            if !last.deferred.isEmpty { Text("延后 \(last.deferred.count) 个目录，未生成新快照").foregroundStyle(.orange) }
        } else if let latest = model.latestSession {
            Text("最近更新 · " + Format.dateTime(latest.finishedAt))
            if let note = latest.note { Text(note).foregroundStyle(.secondary) }
        } else { Text("首次扫描会建立完整的目录缓存。").foregroundStyle(.secondary) }
        Divider()
        HStack {
            Text(model.config.patrol.scheduleLabel)
            Spacer()
            Button("配置") { model.navigate(page: .patrol) }
            Button(pending == nil ? "智能扫描" : "继续校准") { model.scan() }
                .disabled(model.isScanning || model.isCleaning).buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder private var breakdown: some View {
        if let warning { Text(warning).foregroundStyle(.red) }
        else if loading { ProgressView() }
        else {
            let total = groups.reduce(Int64(0)) { $0 + (sizes[$1] ?? 0) }
            HStack(alignment: .lastTextBaseline) {
                Text(Format.bytes(total)).font(.system(size: 26, weight: .bold, design: .rounded))
                Text("SQLite 主库").foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(groups.indices, id: \.self) { i in
                        colors[i].frame(width: geo.size.width * CGFloat(sizes[groups[i]] ?? 0) / CGFloat(max(total,1)))
                    }
                }
            }.frame(height: 10).clipShape(Capsule())
            ForEach(groups.indices, id: \.self) { i in
                HStack {
                    Circle().fill(colors[i]).frame(width: 9, height: 9)
                    Text(groups[i])
                    Spacer()
                    Text(Format.bytes(sizes[groups[i]] ?? 0)).monospacedDigit()
                }
            }
            Divider()
            LabeledContent("写入日志（另计）", value: Format.bytes(sizes["写入日志"] ?? 0))
            Text("共享路径只计一次。主库按数据库逻辑页统计，日志大小随写入变化。").font(.callout).foregroundStyle(.secondary)
        }
    }
}
