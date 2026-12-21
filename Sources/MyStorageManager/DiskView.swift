import MSMCore
import SwiftUI

/// 按同一父目录内的行排序。
enum DiskSortKey {
    case name, bytes, share, delta, contribution, verdict
}

/// 按列比较磁盘行；方向由 `order` 表示，`.reverse` 是降序。
struct DiskSortComparator: SortComparator {
    var key: DiskSortKey
    var order: SortOrder

    init(_ key: DiskSortKey, order: SortOrder = .forward) {
        self.key = key
        self.order = order
    }

    func compare(_ lhs: DiskRow, _ rhs: DiskRow) -> ComparisonResult {
        switch key {
        case .name:
            let result = lhs.name.localizedStandardCompare(rhs.name)
            return order == .reverse ? reversed(result) : result
        case .share:
            return number(Int64(lhs.ratio * 1e9), Int64(rhs.ratio * 1e9))
        case .bytes:
            return number(lhs.bytes, rhs.bytes)
        case .delta, .contribution:
            // 降序（点一次的方向）是增加的在前，升序是减少的在前。
            return ChangeOrder.compare(lhs.deltaSortKey, rhs.deltaSortKey, increasesFirst: order == .reverse)
        case .verdict:
            // 没有结论的行两个方向都排最后；有结论的按金额排。
            if lhs.hasVerdict != rhs.hasVerdict {
                return lhs.hasVerdict ? .orderedAscending : .orderedDescending
            }
            return number(lhs.verdictScore, rhs.verdictScore)
        }
    }

    private func number(_ lhs: Int64, _ rhs: Int64) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        if lhs < rhs { return order == .reverse ? .orderedDescending : .orderedAscending }
        return order == .reverse ? .orderedAscending : .orderedDescending
    }

    private func reversed(_ result: ComparisonResult) -> ComparisonResult {
        switch result {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}

struct DiskFilter: Equatable {
    var size: DiskSizeFilter = .all
    var delta: DiskDeltaFilter = .all
    var share: DiskShareFilter = .all
    var conclusion: DiskConclusionFilter = .all

    var isActive: Bool {
        size != .all || delta != .all || share != .all || conclusion != .all
    }
}

/// 按十进制分段，让 MB 与 GB 级的阈值都容易选中。
struct DiskSizeFilter: Equatable {
    static let steps: [Int64] = [0] + [1_000_000, 10_000_000, 100_000_000, 1_000_000_000,
                                     10_000_000_000, 100_000_000_000].flatMap { unit in
        (1...9).map { Int64($0) * unit }
    } + [1_000_000_000_000]
    static let all = DiskSizeFilter(index: 0)
    let index: Int

    init(index: Int) {
        self.index = min(max(0, index), Self.steps.count - 1)
    }

    var bytes: Int64 { Self.steps[index] }
    var title: String { index == 0 ? "不限" : "≥ " + Format.bytes(bytes) }
    func matches(_ bytes: Int64) -> Bool { bytes >= self.bytes }
}

enum DiskDeltaFilter: String, CaseIterable, Identifiable {
    case all, changed, increased, decreased, unknown, mb100, gb1

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .all: "不限"
        case .changed: "有变化"
        case .increased: "变大"
        case .decreased: "减少"
        case .unknown: "无法比较"
        case .mb100: "变化 ≥ 100 MB"
        case .gb1: "变化 ≥ 1 GB"
        }
    }

    var barTitle: String {
        self == .all ? "变化" : menuTitle
    }

    func matches(_ row: DiskRow) -> Bool {
        switch self {
        case .all:
            true
        case .changed:
            row.deltaSortKey != 0
        case .increased:
            row.deltaSortKey > 0
        case .decreased:
            row.deltaSortKey < 0
        case .unknown:
            row.delta == nil
        case .mb100:
            abs(row.deltaSortKey) >= 100_000_000
        case .gb1:
            abs(row.deltaSortKey) >= 1_000_000_000
        }
    }
}

enum DiskShareFilter: String, CaseIterable, Identifiable {
    case all, p1, p5, p10, p25

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .all: "不限"
        case .p1: "≥ 1%"
        case .p5: "≥ 5%"
        case .p10: "≥ 10%"
        case .p25: "≥ 25%"
        }
    }

    var barTitle: String {
        self == .all ? "占上级" : "占上级 " + menuTitle
    }

    func matches(_ bytes: Int64, of total: Int64) -> Bool {
        guard total > 0 else { return self == .all }
        let ratio = Double(bytes) / Double(total)
        switch self {
        case .all: return true
        case .p1: return ratio >= 0.01
        case .p5: return ratio >= 0.05
        case .p10: return ratio >= 0.10
        case .p25: return ratio >= 0.25
        }
    }
}

enum DiskConclusionKind: Hashable {
    case none, rule, nested, custom, aiDelete, aiReview, aiKeep
}

enum DiskConclusionFilter: String, CaseIterable, Identifiable {
    case all, hasVerdict, cleanable, aiDelete, aiReview, aiKeep, custom, none

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .all: "不限"
        case .hasVerdict: "有结论"
        case .cleanable: "可清理"
        case .aiDelete: "AI 建议删除"
        case .aiReview: "AI 需要分析"
        case .aiKeep: "AI 建议保留或禁止删除"
        case .custom: "自定义清理项"
        case .none: "没有结论"
        }
    }

    var barTitle: String {
        self == .all ? "建议" : menuTitle
    }

    func matches(_ kind: DiskConclusionKind) -> Bool {
        switch self {
        case .all:
            true
        case .hasVerdict:
            kind != .none
        case .cleanable:
            switch kind {
            case .rule, .nested, .custom, .aiDelete: true
            default: false
            }
        case .aiDelete:
            kind == .aiDelete
        case .aiReview:
            kind == .aiReview
        case .aiKeep:
            kind == .aiKeep
        case .custom:
            kind == .custom
        case .none:
            kind == .none
        }
    }
}

struct DiskRow: Identifiable, Hashable {
    var id: String { path }
    var path: String
    var name: String
    var bytes: Int64
    var files: Int64
    var dirs: Int64
    var newest: Int64
    var isDirectory: Bool
    var flags: NodeFlags
    var previousBytes: Int64?
    var delta: Int64?
    var ratio: Double = 0
    var kind: DiskConclusionKind = .none
    var expandable = false
    var removed = false
    /// 这一行本身就是因为权限没扫到的目录：增量列显示「未授权跳过」，排序和筛选按无变化。
    var isSkipped: Bool = false
    /// 其下未授权跳过目录在基准快照里的大小合计。
    var hiddenSkipped: Int64 = 0
    /// 百分比分母：基准快照大小扣掉其中未授权跳过的部分。
    var percentBase: Int64?
    /// 表头排序用：仅使用可比较的增量。
    var deltaSortKey: Int64 {
        if isSkipped { return 0 }
        if let delta { return delta }
        return 0
    }
    /// 结论列对应的金额，由视图在排序前填好。
    var verdictScore: Int64 = 0
    /// 是否有结论（AI、规则、包含的可清理项或自定义清理项），由视图在排序前填好。
    var hasVerdict: Bool = false
}

private struct DiskStatusBar: View {
    @Environment(AppModel.self) private var model


    private enum Kind { case idle, scan, clean, done }

    var body: some View {
        let kind = currentKind
        if kind != .idle {
            HStack(spacing: 10) {
                Text(title(kind)).font(.callout.weight(.medium)).lineLimit(1)
                if kind != .done {
                    progressBar(kind).frame(width: 100, height: 5)
                    sub(kind)
                }
                Spacer(minLength: 0)
                right(kind)
            }.padding(.horizontal, 16).frame(height: 31)
                .background(background(kind))
        }
    }

    private var currentKind: Kind {
        if model.isCleaning { return .clean }
        if model.isScanning { return .scan }
        if !model.aiRunning.isEmpty { return .scan }
        if model.completedCleanup != nil || model.toast != nil { return .done }
        return .idle
    }

    private func background(_ kind: Kind) -> Color {
        switch kind {
        case .idle: Color.cardSurface
        // 系统色加透明度：深色、浅色外观下都和文字保持对比，不能写死浅色色值。
        case .scan: Color.blue.opacity(0.14)
        case .clean: Color.orange.opacity(0.16)
        case .done: Color.indigo.opacity(0.15)
        }
    }

    private func title(_ kind: Kind) -> String {
        switch kind {
        case .idle:
            let root = model.primaryRoot ?? "/"
            let where_ = root == "/" ? "整个磁盘（/）" : PathUtil.display(root)
            let at = "磁盘"
            return "\(at) · \(where_)"
        case .scan:
            if !model.aiRunning.isEmpty {
                return "AI 分析 \(model.aiRunning.count) 项"
            }
            let progress = model.scanProgress
            return "刷新 \(PathUtil.display(model.scanPath))" + (progress.map { $0.phase.isEmpty ? "" : " · \($0.phase)" } ?? "")
        case .clean:
            guard let progress = model.cleanupProgress else { return "正在清理" }
            if progress.phase == "更新缓存" { return "更新缓存" }
            return "正在清理 · 第 \(min(progress.index + 1, max(progress.total, 1)))/\(max(progress.total, 1)) 个文件夹"
        case .done:
            if let result = model.completedCleanup {
                let folders = result.items.filter { $0.kind == "path" || $0.kind == "path-group" }.count
                return "清理完成：移除 \(Format.bytes(result.run.removedBytes))（\(folders) 个文件夹）"
            }
            return model.toast ?? ""
        }
    }

    @ViewBuilder
    private func right(_ kind: Kind) -> some View {
        switch kind {
        case .idle:
            EmptyView()
        case .scan:
            if !model.aiRunning.isEmpty {
                Text("常驻 dsh").font(.callout).foregroundStyle(.secondary)
            } else if let progress = model.scanProgress {
                HStack(spacing: 8) {
                    if progress.steps > 0 {
                        Text("\(min(progress.step, progress.steps))/\(progress.steps)").monospacedDigit()
                    } else if progress.directories > 0 {
                        Text("已读 \(progress.directories) 个目录").monospacedDigit()
                    }
                    if progress.elapsed >= 1 { Text(Format.duration(progress.elapsed)).monospacedDigit() }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        case .clean:
            if let progress = model.cleanupProgress, let started = model.cleaningStartedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(spacing: 6) {
                        if !model.cleanupQueue.isEmpty { Text("排队 \(model.cleanupQueue.count)") }
                        Text("已移除 \(Format.bytes(progress.bytesDone)) / \(Format.bytes(progress.bytesTotal))")
                        Text("\(max(0, Int(context.date.timeIntervalSince(started)))) 秒")
                    }
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
            }
        case .done:
            Button("知道了") { model.dismissStatus() }
                .controlSize(.small)
        }
    }

    @ViewBuilder
    private func progressBar(_ kind: Kind) -> some View {
        switch kind {
        case .idle:
            RoundedRectangle(cornerRadius: 4).fill(Color.clear)
        case .scan:
            if !model.aiRunning.isEmpty {
                StripeBar(color: .accentColor)
            } else if let progress = model.scanProgress, progress.steps > 0 {
                Bar(value: Double(min(progress.step, progress.steps)), total: Double(progress.steps), color: .accentColor)
            } else {
                StripeBar(color: .accentColor)
            }
        case .clean:
            if let progress = model.cleanupProgress, progress.bytesTotal > 0 {
                Bar(value: Double(progress.bytesDone), total: Double(progress.bytesTotal), color: .orange)
            } else {
                StripeBar(color: .orange)
            }
        case .done:
            RoundedRectangle(cornerRadius: 4).fill(Color.indigo)
        }
    }

    @ViewBuilder
    private func sub(_ kind: Kind) -> some View {
        switch kind {
        case .idle: EmptyView()
        case .scan:
            if !model.aiRunning.isEmpty {
                Text(model.aiRunning.keys.sorted().prefix(3).map(PathUtil.display).joined(separator: "、"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Text(model.scanProgress?.current.map(PathUtil.display) ?? model.scanProgress?.phase ?? "")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        case .clean:
            if let progress = model.cleanupProgress {
                if progress.phase == "更新缓存" {
                    Text("")
                } else {
                    let path = progress.itemPath.map(PathUtil.display) ?? progress.title
                    Text("\(path)（\(progress.itemMode ?? "整个文件夹")）· 这个文件夹 \(progress.filesDone) / \(progress.filesTotal)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        case .done:
            Text(model.completedCleanup != nil ? "记录在「历史」里" : "")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
    }
}

private struct Bar: View {
    var value: Double
    var total: Double
    var color: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.1))
                RoundedRectangle(cornerRadius: 4)
                    .fill(color)
                    .frame(width: max(0, min(proxy.size.width, proxy.size.width * CGFloat(total > 0 ? value / total : 0))))
            }
        }
    }
}

private struct StripeBar: View {
    var color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { timeline in
            Canvas { context, size in
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(color.opacity(0.22)))
                let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1)
                let shift = CGFloat(phase) * 16
                var x = -24 + shift
                while x < size.width + 24 {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: size.height))
                    path.addLine(to: CGPoint(x: x + 8, y: size.height))
                    path.addLine(to: CGPoint(x: x + 8 + size.height, y: 0))
                    path.addLine(to: CGPoint(x: x + size.height, y: 0))
                    path.closeSubpath()
                    context.fill(path, with: .color(color.opacity(0.5)))
                    x += 16
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }
}

// MARK: - 目录树

/// 只在查询或数据变化时重算，不让选中行、Git 状态和进度更新触发全树排序。
private struct ListingRequest: Equatable {
    let revision: UUID
    let expansion: DiskExpansion
    let only: Bool
    let query: String
    let filter: DiskFilter
    let sort: DiskSortComparator
    let verdictRevision: Int
}

struct DiskView: View {
    @State private var result = DiskListing()
    @State private var resultKey: String?
    @State private var listedRevision: UUID?
    @Environment(AppModel.self) private var model
    @State private var tree: DiskTree?
    @State private var loadedKey = ""
    @State private var problem: String?
    @State private var pendingPlan: CleanupPlan?
    @State private var showCleanupQueue = false
    @State private var selectionAnchor: String?
    @State private var scrollTarget: String?

    private var state: SnapshotDiffState { model.diffState }
    private var root: String { model.diskRoot ?? "/" }
    private var sessions: [ScanSession] { model.sessions.filter { $0.root == root } }
    private var period: DiskPeriod {
        let all = sessions
        let latest = root == model.primaryRoot ? model.latestSession : all.first
        let end = all.first { $0.id == state.toID } ?? latest
        let manual = all.first { $0.id == state.fromID && $0.finishedAt < (end?.finishedAt ?? .distantPast) }
        // 删除最新快照后，缓存可能比剩余快照新。不能把不同时间的目录混在同一次对比里。
        let scanned = model.roots.first { $0.path == root }?.scanAt
        let historical = end?.id != latest?.id || (end.map { (scanned ?? .distantPast) > $0.finishedAt } ?? false)
        let auto = root == model.primaryRoot && end?.id == latest?.id
            ? model.baselineSession : all.first { $0.finishedAt < (end?.finishedAt ?? .distantPast) }
        let title = (manual != nil && manual?.id != auto?.id) || end?.id != latest?.id ? "自定义" : root == model.primaryRoot ? model.baselineChoice.title : "较上次"
        return DiskPeriod(from: manual ?? auto, to: end, historical: historical,
                          title: end == nil ? "暂无快照" : (manual ?? auto) == nil ? "暂无基准" : title)
    }
    private var key: String {
        "\(model.snapshotRevision)|\(root)|\(period.from?.id ?? -1)|\(period.to?.id ?? -1)|\(model.lastOutcome?.session?.id ?? -1)"
    }
    private var filtering: Bool {
        model.diskFilter.isActive || state.searching
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                DiskHeader(tree: loadedKey == key ? tree : nil, period: period, width: geo.size.width)
                if model.roots.isEmpty {
                    EmptyState(symbol: "internaldrive", title: "还没有扫描快照", message: "扫描后可在目录树中查看占用和变化。",
                               action: model.isScanning ? nil : ("智能扫描", { model.scan() }))
                } else if let problem {
                    EmptyState(symbol: "exclamationmark.triangle", title: "无法读取快照", message: problem,
                               action: ("重新读取", { Task { await load() } }))
                } else if let tree, loadedKey == key {
                    content(tree, width: geo.size.width)
                } else {
                    ProgressView("读取快照…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .tint(DiskStyle.accent)
        .task(id: key) { await load() }
        .task(id: state.expansion.opened) { await populate() }
        .onChange(of: model.diskSelection) { _, selection in
            if let path = selection.first, selection.count == 1,
               PathUtil.parent(path) == model.browserPath && model.browserPath != root,
               state.expansion.mode == .manual, !state.expansion.opened.contains(model.browserPath) {
                reveal(model.browserPath)
            }
        }
        .onChange(of: model.browserPath) { _, path in reveal(path) }
        .onChange(of: state.query) { state.search = DiskExpansion(mode: .matches) }
        .onChange(of: model.page, initial: true) { _, page in
            if page == .diff { state.comparing = true }
        }
        .sheet(item: Binding(get: { pendingPlan.map(PlanBox.init) }, set: { pendingPlan = $0?.plan })) { box in
            PlanConfirmSheet(plan: box.plan)
        }
        .sheet(isPresented: $showCleanupQueue) {
            ManualCleanupSheet { plan in
                pendingPlan = plan
            }
        }
    }

    private func content(_ tree: DiskTree, width: CGFloat) -> some View {
        let ready = resultKey == loadedKey
        let listing = ready ? result : DiskListing()
        let lines = listing.rows
        let watched = Set(model.watched)
        let selection = model.diskSelection
        let selected = selection.compactMap { listing.rowByID[$0] }
        let showFloatingInspector = state.showInspector && !selected.isEmpty
        let panel: CGFloat = width > 1080 ? 316 : 276
        // 未选中时目录树享受 100% 全幅宽度，按需浮现检查器时不再制造 306px 空列。
        let layout = DiskColumns(width: width - (showFloatingInspector ? panel + 14 : 0), compare: state.comparing)
        let sort = model.diskSortOrder.first ?? DiskSortComparator(.bytes, order: .reverse)
        let request = ListingRequest(revision: tree.revision, expansion: state.expansion,
                                     only: state.changesOnly, query: state.query,
                                     filter: model.diskFilter, sort: sort, verdictRevision: model.verdictRevision)
        let currentPeriod = period
        let totalAdded = tree.rootAddedBytes
        let hasPeriod = currentPeriod.from != nil

        return ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: true) {
                    VStack(spacing: 0) {
                        columns(layout)
                        Divider().opacity(0.45)
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(spacing: 2) {
                                    ForEach(lines) { line in
                                        VStack(spacing: 0) {
                                            DiskRowContent(line: line, layout: layout, totalAdded: totalAdded, hasPeriod: hasPeriod, only: state.changesOnly,
                                                           git: model.gitMarks[line.id] ?? gitStatus(line.row), watched: watched.contains(line.id),
                                                           locked: model.isLocked(line.id), queued: model.isQueuedForCleanup(line.id), selected: selection.contains(line.id)) { name in
                                                activate(line, name: name)
                                            }.equatable()
                                            .contextMenu { menu(line.row) }
                                            ForEach(line.remainders) { more in
                                                showRemaining(more, layout: layout)
                                            }
                                        }
                                    }
                                    ForEach(listing.rootRemainders) { more in
                                        showRemaining(more, layout: layout)
                                    }
                                }
                                .padding(.top, 4)
                                .padding(.bottom, 76)
                                .animation(SpatialMetrics.snappySpring, value: lines.map(\.id))
                            }
                            .onChange(of: scrollTarget.flatMap { target in
                                ready && listedRevision == request.revision && listing.rowByID[target] != nil ? target : nil
                            }, initial: true) { _, target in
                                if let target {
                                    proxy.scrollTo(target, anchor: .center)
                                    scrollTarget = nil
                                }
                            }
                            .overlay {
                                if !ready {
                                    ProgressView().controlSize(.small)
                                } else if lines.isEmpty && listing.rootRemainders.isEmpty {
                                    EmptyState(symbol: "magnifyingglass", title: "没有匹配的项目",
                                               message: "仅计算两侧都有记录的变化。",
                                               action: ("清除筛选", resetFilters))
                                }
                            }
                        }
                    }
                    .frame(width: layout.name + layout.size + layout.share + layout.change + layout.verdict + 32)
                }
                .frame(maxWidth: .infinity)
                .padding(.trailing, showFloatingInspector ? panel + 12 : 0)
                .animation(SpatialMetrics.spring, value: showFloatingInspector)
            }

            // 底部柔和渐进遮罩，避免滚动文字直接撞在悬浮胶囊背后
            LinearGradient(
                colors: [Color.clear, Color.black.opacity(0.28)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 72)
            .allowsHitTesting(false)
            .padding(.trailing, showFloatingInspector ? panel + 12 : 0)
            .zIndex(15)

            // 底部居中悬浮液态玻璃筛选胶囊（L2.5）
            FloatingDiskDock(
                state: state,
                period: currentPeriod,
                sessions: sessions,
                hasTree: true,
                expandedAll: state.expansion.mode == .all,
                toggleAll: {
                    withAnimation(SpatialMetrics.spring) {
                        state.expansion = state.expansion.mode == .all ? DiskExpansion() : DiskExpansion(mode: .all)
                    }
                },
                reset: resetFilters
            )
            .padding(.bottom, 14)
            .padding(.trailing, showFloatingInspector ? panel + 12 : 0)
            .animation(SpatialMetrics.spring, value: showFloatingInspector)
            .zIndex(20)

            // 按需浮现的右侧悬浮毛玻璃检查器（L3）
            if showFloatingInspector {
                HStack {
                    Spacer()
                    InspectorView(selectedRows: selected, period: currentPeriod, totalAdded: totalAdded,
                                  moveSelection: moveSelection,
                                  locate: { scrollTarget = $0 },
                                  close: {
                                      withAnimation(SpatialMetrics.spring) {
                                          model.diskSelection = []
                                      }
                                  })
                        .frame(width: panel)
                        .padding(.vertical, 10)
                        .padding(.trailing, 10)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
                .zIndex(30)
            }
        }
        .animation(SpatialMetrics.spring, value: showFloatingInspector)
        .task(id: request) { await refreshListing(request) }
    }

    private func refreshListing(_ request: ListingRequest) async {
        guard let tree, tree.revision == request.revision else { return }
        let id = loadedKey
        let values = verdicts
        let worker = Task.detached(priority: .userInitiated) {
            tree.lines(expansion: request.expansion, only: request.only, query: request.query,
                       filter: request.filter, sort: request.sort, verdicts: values)
        }
        let next = await withTaskCancellationHandler {
            await worker.value
        } onCancel: { worker.cancel() }
        guard !Task.isCancelled, id == key, self.tree?.revision == request.revision else { return }
        result = next
        resultKey = id
        listedRevision = request.revision
    }

    private func showRemaining(_ more: DiskRemainder, layout: DiskColumns) -> some View {
        Button {
            if more.zero { state.expansion.zeros.insert(more.parent) }
            else { state.expansion.revealed.insert(more.parent) }
        } label: {
            Label(more.zero ? "显示 \(more.count) 个 0 B 项目" : "显示其余 \(more.count) 项", systemImage: "ellipsis.circle")
                .padding(.leading, 16 + min(CGFloat(more.depth) * layout.indent, layout.name - 96))
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).font(.callout.weight(.medium)).foregroundStyle(DiskStyle.accent)
        .help("默认只显示前 20 项中占上级超过 1% 的项目。0 B 项单独展开。")
    }

    private func columns(_ layout: DiskColumns) -> some View {
        HStack(spacing: 0) {
            column("目录名称", .name).frame(width: layout.name, alignment: .leading)
            column(layout.compare ? "之前 → 现在" : "占用空间", .bytes).frame(width: layout.size, alignment: .leading)
            column(state.changesOnly ? "同级占比" : "占上级", .share).frame(width: layout.share, alignment: .leading)
            HStack(spacing: 4) {
                column(period.from == nil ? "变化" : period.title + "变化", model.diskSortOrder.first?.key == .contribution ? .contribution : .delta)
                Menu {
                    Button("变化量 · 增长优先") { model.diskSortOrder = [.init(.delta, order: .reverse)] }
                    Button("变化量 · 减少优先") { model.diskSortOrder = [.init(.delta)] }
                } label: { Image(systemName: "arrow.up.arrow.down") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("变化排序方式")
                Spacer(minLength: 0)
                Text("新增占比").frame(width: layout.compact ? 64 : 76, alignment: .leading)
                    .help("该项增长占本次对比总新增的比例。仅统计增长项，减少项显示横线。")
            }.frame(width: layout.change).disabled(period.from == nil)
            column("建议", .verdict).frame(width: layout.verdict, alignment: .leading)
        }
        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
        .padding(.horizontal, 16).frame(height: 33).background(.secondary.opacity(0.05))
    }

    private func column(_ name: String, _ key: DiskSortKey) -> some View {
        let active = model.diskSortOrder.first?.key == key
        let down = model.diskSortOrder.first?.order == .reverse
        return Button {
            let ascending = active ? down : key == .name
            model.diskSortOrder = [.init(key, order: ascending ? .forward : .reverse)]
        } label: {
            HStack(spacing: 2) {
                Text(name)
                if active { Image(systemName: down ? "arrow.down" : "arrow.up") }
            }
        }.buttonStyle(.plain)
    }

    private var manualQueueBar: some View {
        HStack(spacing: 12) {
            Label("待清理清单 · \(model.manualCleanupQueue.count) 项", systemImage: "tray.full.fill")
                .fontWeight(.semibold)
                .foregroundStyle(.orange)
            Text("预计 \(Format.bytes(model.manualCleanupTotalBytes))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Spacer()
            Button("查看清单") { showCleanupQueue = true }
            Button("清空") { model.clearCleanupQueue() }
            Button("一键清理…") {
                let plan = model.manualCleanupPlan()
                if !plan.items.isEmpty { pendingPlan = plan }
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isScanning || model.lockBusy)
        }
        .controlSize(.small)
        .font(.callout)
        .padding(.horizontal, 18)
        .frame(height: 44)
        .background(Color.orange.opacity(0.08))
    }

    private func footer(_ count: Int, tree: DiskTree) -> some View {
        HStack(spacing: 16) {
            Text("\(count) 项")
            if let end = period.to {
                Text("快照  " + (period.from.map { Format.dateTime($0.finishedAt) + " → " } ?? "暂无基准 · ") + Format.dateTime(end.finishedAt))
            }
            if let warning = tree.warning {
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).help(warning)
            }
            Spacer()
            if filtering || state.changesOnly { Button("清除筛选", action: resetFilters) }
            Button("扫描与快照") { model.navigate(page: .storage) }
        }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
            .lineLimit(1).padding(.horizontal, 21).frame(height: 37).background(.secondary.opacity(0.035))
    }

    private var verdicts: [String: DiskConclusionKind] {
        guard !period.historical else { return [:] }
        var values = [String: DiskConclusionKind]()
        for folder in model.ruleFolders {
            values[folder.path] = .rule
            var p = PathUtil.parent(folder.path)
            while p != "/" && !p.isEmpty && values[p] == nil {
                values[p] = .nested
                p = PathUtil.parent(p)
            }
        }
        for rule in model.config.customRules {
            if case .paths(let paths) = rule.target {
                for path in paths { values[PathUtil.normalize(path)] = .custom }
            }
        }
        for (path, result) in model.aiResults {
            switch result.reply.verdict {
            case .delete: values[path] = .aiDelete
            case .review: values[path] = .aiReview
            case .keep, .forbid: values[path] = .aiKeep
            }
        }
        return values
    }

    private func gitStatus(_ row: DiskRow) -> String? {
        if row.name == ".git" { return "仓库数据" }
        switch model.gitStatus(for: row.path, in: PathUtil.parent(row.path))?.state {
        case .modified: return "有修改"
        case .untracked: return "未跟踪"
        case .ignored: return "已忽略"
        case .repoData: return "仓库数据"
        case nil: return nil
        }
    }

    private func resetFilters() {
        model.diskFilter = DiskFilter()
        state.query = ""
        state.changesOnly = false
    }

    private func moveSelection(_ step: Int) {
        let rows = result.rows
        let focus = model.diskSelection.count == 1 ? (model.diskSelection.first ?? "") : ""
        let index = (rows.firstIndex { $0.id == focus } ?? (step > 0 ? -1 : rows.count)) + step
        guard rows.indices.contains(index) else { return }
        let target = rows[index].id
        model.diskSelection = [target]
        selectionAnchor = target
        scrollTarget = target
    }

    private func activate(_ line: DiskLine, name: Bool) {
        let flags = NSEvent.modifierFlags
        let toggle = flags.contains(.command) || flags.contains(.control) || AppDelegate.lastLeftClickHadControl
        let shift = flags.contains(.shift)
        AppDelegate.lastLeftClickHadControl = false
        if toggle || shift {
            let outcome = DiskSelectionLogic.apply(
                clicked: line.id,
                in: result.rows.map(\.id),
                current: model.diskSelection,
                anchor: selectionAnchor,
                modifiers: .init(toggle: toggle, shift: shift)
            )
            model.diskSelection = outcome.selection
            selectionAnchor = outcome.anchor
            return
        }
        model.diskSelection = [line.id]
        selectionAnchor = line.id
        state.showInspector = true
        if name && line.branch {
            withAnimation(SpatialMetrics.snappySpring) {
                state.expansion.toggle(line)
            }
            if !line.open && !period.historical { model.loadGitStatuses(for: line.id) }
        }
    }

    @ViewBuilder private func menu(_ row: DiskRow) -> some View {
        let rows: [DiskRow] = if model.diskSelection.contains(row.path) {
            model.diskSelection.compactMap { result.rowByID[$0] }
        } else {
            [row]
        }
        Button("复制路径") { model.copy(rows.map(\.path).joined(separator: "\n")) }
        if !period.historical && !rows.contains(where: \.removed) {
            Button("在 Finder 中显示") { rows.forEach { model.reveal($0.path) } }
            Button(model.isWatched(row.path) ? "取消关注" : "加入我的关注") { model.toggleWatch(row.path) }
            if ProtectedPaths.permanentLock(row.path) {
                Label("永久保护此目录", systemImage: "lock.fill")
            } else {
                Button(model.isLocked(row.path) ? "解除保护" : "添加保护锁") { model.toggleLock(row.path) }
            }
            Button("AI 分析") { rows.forEach { model.analyze(path: $0.path) } }
            if let repo = model.repository(containing: row.path) {
                Button("在 Git 页查看") { model.focusGit(worktree: repo.worktree.path) }
            }
            let eligible = rows.filter { model.canQueueForCleanup($0) }
            if !eligible.isEmpty {
                Divider()
                let allQueued = eligible.allSatisfy { model.isQueuedForCleanup($0.path) }
                Button(allQueued ? "移出待清理清单" : (eligible.count > 1 ? "加入待清理清单（\(eligible.count) 项）" : "加入待清理清单")) {
                    if allQueued { model.removeFromCleanupQueue(eligible.map(\.path)) }
                    else { model.addToCleanupQueue(eligible) }
                }
                if eligible.count == rows.count {
                    if rows.allSatisfy(\.isDirectory) {
                        let allCustom = rows.allSatisfy { model.isCustom($0.path) }
                        Button(allCustom ? "移出自定义清理项" : "设为自定义清理项…") {
                            if allCustom { rows.forEach { model.toggleCustom($0.path) } }
                            else { model.editRules(rows.map(\.path)) }
                        }
                    }
                    Button("立即清理 \(rows.count) 项…") { pendingPlan = model.diskPlan(rows) }
                }
            }
        }
    }

    private func reveal(_ path: String) {
        resetFilters()
        state.normal.reveal(path, under: root)
        scrollTarget = model.diskSelection.first ?? path
    }

    private func load() async {
        guard let cache = model.reader, let store = model.readerSessions, !model.roots.isEmpty else { return }
        let id = key, path = root, interval = period
        problem = nil
        let initial = state.root != path
        if initial {
            state.normal = DiskExpansion()
            state.changes = DiskExpansion(mode: .matches)
            state.search = DiskExpansion(mode: .matches)
            for selection in model.diskSelection {
                state.normal.reveal(PathUtil.parent(selection), under: path)
            }
            if model.browserPath != path { state.normal.reveal(model.browserPath, under: path) }
        }
        let paths = state.normal.opened
        do {
            let result = try await Task.detached {
                try DiskTree.read(root: path, period: interval, store: store, cache: cache, opening: paths, initial: initial)
            }.value
            guard !Task.isCancelled, key == id else { return }
            state.root = path
            tree = result
            loadedKey = id
            if initial { state.normal.opened.formUnion(result.loaded.subtracting([path])) }
            if interval.from == nil { state.changesOnly = false }
            if initial && model.diskSelection.isEmpty, let largest = result.children[path]?.max(by: { $0.bytes < $1.bytes }) {
                model.diskSelection = [largest.path]
            }
            if initial || model.browserPath != path { scrollTarget = model.diskSelection.first }
            if !interval.historical {
                for p in result.loaded { model.loadGitStatuses(for: p) }
            }
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }

    private func populate() async {
        guard let value = tree, let reader = model.reader, loadedKey == key, !period.historical else { return }
        let paths = state.expansion.opened.subtracting(value.loaded)
        guard !paths.isEmpty else { return }
        let id = key
        let treeRoot = value.root
        let subset = value.indexedSubset(for: paths)
        do {
            let updates = try await Task.detached(priority: .userInitiated) {
                try DiskTree.fetchChildren(paths: paths, root: treeRoot, indexed: subset, cache: reader)
            }.value
            guard !Task.isCancelled, id == key else { return }
            tree?.applyPopulated(updates)
        } catch {
            if !Task.isCancelled { problem = error.localizedDescription }
        }
    }
}

extension AppModel {
    func diskPlan(_ rows: [DiskRow]) -> CleanupPlan {
        let top = rows.filter { row in !rows.contains { PathUtil.isAncestor($0.path, of: row.path) } }
        return CleanupPlan(title: "磁盘手动清理", items: top.map { row in
            PlanItem(id: "path:" + row.path, title: row.name, ruleID: customRule(for: row.path)?.id,
                     action: .removePath(row.path), estimatedBytes: row.bytes, risk: .review,
                     reason: "在磁盘页手动选择", alwaysDelete: false)
        })
    }
}
