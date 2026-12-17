import MSMCore
import SwiftUI

/// 快照对比页的状态放在 AppModel 里：切到别的标签再回来时不用重读快照、重建差异树，展开和筛选也保留。
@MainActor
@Observable
final class SnapshotDiffState {
    var fromID: Int64?
    var toID: Int64?
    var mode: SnapshotDiffMode = .tree
    var filter: SnapshotDiffFilter = .all
    var threshold: Int64 = 100_000_000
    var query: String = ""
    var sortOrder: [DiffSortComparator] = [DiffSortComparator(.delta, order: .reverse)]
    var expanded: Set<String> = Set<String>()
    var diff: SnapshotDiff?
    var loading: Bool = false
    var loadGeneration: Int = 0
    var expansionKey: String = ""
    var shown = DiffPresentation()
    var quickTargets: [String: ScanSession] = [:]
    /// 上一次算好 diff 时的输入；输入没变就直接复用。
    var loadedKey = ""
}

enum SnapshotDiffMode: String, CaseIterable, Identifiable {
    case tree, sources
    var id: String { rawValue }
    var title: String { self == .tree ? "按目录" : "变化来源" }
}

struct DiffPresentation {
    var counts: [SnapshotDiffFilter: Int] = [:]
    var roots: [DiffTreeItem] = []
    var flat: [DiffRow] = []
    var maxBar: Int64 = 1
    var largestGrow: String?
    var largestShrink: String?
}

struct DiffTreeItem: Identifiable {
    var row: DiffRow
    var children: [DiffTreeItem]
    var id: String { row.id }
}

/// 快照对比：两份扫描快照的目录差异，和磁盘页共用「扣掉未授权跳过」的口径。
struct SnapshotDiffView: View {
    @Environment(AppModel.self) private var model

    private var state: SnapshotDiffState { model.diffState }
    private var bindableState: Bindable<SnapshotDiffState> { Bindable(model.diffState) }
    /// 状态都在 model.diffState 里，下面只是转发。
    private var fromID: Int64? { get { state.fromID } nonmutating set { state.fromID = newValue } }
    private var toID: Int64? { get { state.toID } nonmutating set { state.toID = newValue } }
    private var mode: SnapshotDiffMode { get { state.mode } nonmutating set { state.mode = newValue } }
    private var filter: SnapshotDiffFilter { get { state.filter } nonmutating set { state.filter = newValue } }
    private var threshold: Int64 { get { state.threshold } nonmutating set { state.threshold = newValue } }
    private var query: String { get { state.query } nonmutating set { state.query = newValue } }
    private var sortOrder: [DiffSortComparator] { get { state.sortOrder } nonmutating set { state.sortOrder = newValue } }
    private var expanded: Set<String> { get { state.expanded } nonmutating set { state.expanded = newValue } }
    private var diff: SnapshotDiff? { get { state.diff } nonmutating set { state.diff = newValue } }
    private var loading: Bool { get { state.loading } nonmutating set { state.loading = newValue } }
    private var loadGeneration: Int { get { state.loadGeneration } nonmutating set { state.loadGeneration = newValue } }
    private var expansionKey: String { get { state.expansionKey } nonmutating set { state.expansionKey = newValue } }
    private var shown: DiffPresentation { get { state.shown } nonmutating set { state.shown = newValue } }
    private var quickTargets: [String: ScanSession] { get { state.quickTargets } nonmutating set { state.quickTargets = newValue } }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let diff {
                tiles(diff)
                if !diff.topSkipped.isEmpty { permissionBar(diff) }
                toolbar(diff)
                Divider()
                table(diff)
            } else if loading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在读取两份快照…").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyState(
                    symbol: "arrow.left.arrow.right",
                    title: rootSessions.isEmpty ? "还没有快照" : "选择两份快照对比",
                    message: "",
                    action: rootSessions.isEmpty && !model.isScanning ? ("扫描整个磁盘", { model.scan() }) : nil
                )
            }
        }
        .onAppear {
            prepareSelection()
            refreshQuickTargets()
        }
        .task(id: loadKey) { await load() }
        .onChange(of: toID) { _, _ in
            if let to = selectedTo, let from = selectedFrom, from.id >= to.id {
                fromID = (try? model.engine?.sessions.previous(of: to))??.id
            }
            refreshQuickTargets()
        }
        .onChange(of: model.sessions.first?.id) { _, _ in refreshQuickTargets() }
        .onChange(of: filter) { _, _ in recompute() }
        .onChange(of: query) { _, _ in recompute() }
        .onChange(of: sortOrder) { _, _ in recompute() }
        .onChange(of: mode) { _, _ in recompute() }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 8) {
            Text("快照对比").font(.title2.weight(.semibold))
            Text("从").font(.callout).foregroundStyle(.secondary)
            Picker("从", selection: bindableState.fromID) {
                ForEach(fromSessions) { session in
                    Text(sessionLabel(session)).tag(Optional(session.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 210)

            Text("到").font(.callout).foregroundStyle(.secondary)
            Picker("到", selection: bindableState.toID) {
                ForEach(toSessions) { session in
                    Text(sessionLabel(session)).tag(Optional(session.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 210)

            if loading { ProgressView().controlSize(.small) }
            Spacer(minLength: 8)
            quickSegment
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var quickSegment: some View {
        HStack(spacing: 1) {
            quickButton("和上一次", offset: nil)
            quickButton("1 天前", offset: 86_400)
            quickButton("7 天前", offset: 7 * 86_400)
        }
        .padding(2)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
    }

    private func quickButton(_ title: String, offset: TimeInterval?) -> some View {
        let target = quickTargets[title]
        let active = target != nil && fromID == target?.id && toID == latestSession?.id
        return Button {
            guard let target else { return }
            fromID = target.id
            toID = latestSession?.id
        } label: {
            Text(title)
                .font(.caption.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(active ? Color(nsColor: .controlBackgroundColor) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .opacity(target == nil ? 0.35 : 1)
    }

    // MARK: - 数字块

    private func tiles(_ diff: SnapshotDiff) -> some View {
        let summary = diff.summary()
        let from = selectedFrom ?? diffSourceFallback(diff)
        let to = selectedTo
        let usedDelta = from.flatMap { before in to.map { $0.volumeUsed - before.volumeUsed } } ?? 0
        let totalDelta = from.flatMap { before in to.map { $0.totalBytes - before.totalBytes } } ?? 0
        return HStack(spacing: 10) {
            tile(
                title: "已用空间（整个卷）",
                value: signed(usedDelta),
                percent: from.flatMap { Format.changePercent(usedDelta, from: $0.volumeUsed) },
                detail: from.flatMap { before in to.map { "\(Format.bytes(before.volumeUsed)) → \(Format.bytes($0.volumeUsed))" } } ?? "",
                tint: usedDelta > 0 ? .red : (usedDelta < 0 ? .green : .primary)
            )
            tile(
                title: "扫描到的总量",
                value: signed(totalDelta),
                percent: from.flatMap { Format.changePercent(totalDelta, from: $0.totalBytes) },
                detail: from.flatMap { before in to.map { "\(Format.bytes(before.totalBytes)) → \(Format.bytes($0.totalBytes))" } } ?? "",
                tint: totalDelta > 0 ? .red : (totalDelta < 0 ? .green : .primary)
            )
            tile(
                title: "变大",
                value: signed(summary.grewBytes),
                percent: nil,
                detail: "\(summary.grewCount) 处 · 最大 \(shown.largestGrow ?? "—")",
                tint: .red,
                action: { toggleFilter(.grew) }
            )
            tile(
                title: "减少",
                value: signed(summary.shrankBytes),
                percent: nil,
                detail: "\(summary.shrankCount) 处 · 最大 \(shown.largestShrink ?? "—")",
                tint: .green,
                action: { toggleFilter(.shrank) }
            )
            tile(
                title: "未授权跳过（不计入变化）",
                value: summary.skippedBytes > 0 ? Format.bytes(summary.skippedBytes) : "—",
                percent: nil,
                detail: summary.skippedCount > 0 ? "\(summary.skippedCount) 个目录 · 上次的大小" : "没有",
                tint: .secondary,
                action: { toggleFilter(.skipped) }
            )
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func tile(
        title: String, value: String, percent: String?, detail: String,
        tint: Color, action: (() -> Void)? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(.title3.weight(.bold).monospacedDigit()).foregroundStyle(tint).lineLimit(1)
                if let percent {
                    Text(percent).font(.caption.monospacedDigit()).foregroundStyle(tint.opacity(0.8))
                }
            }
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { action?() }
    }

    private func sources(_ diff: SnapshotDiff, sign: Int64) -> [SnapshotDiffNode] {
        diff.sources().filter { !$0.isSkipped && ($0.real ?? 0) * sign > 0 }
            .sorted { abs($0.real ?? 0) > abs($1.real ?? 0) }
    }

    // MARK: - 权限提示

    private func permissionBar(_ diff: SnapshotDiff) -> some View {
        HStack(spacing: 10) {
            Tag(text: "权限", tint: .orange)
            Text("这次扫描没有完全磁盘访问权限，跳过了 \(diff.topSkipped.map { PathUtil.display($0.path) }.joined(separator: "、"))")
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button("去授权") { model.focusPermissionSettings() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    // MARK: - 工具行

    private func toolbar(_ diff: SnapshotDiff) -> some View {
        let counts = shown.counts
        return HStack(spacing: 10) {
            Picker("模式", selection: bindableState.mode) {
                ForEach(SnapshotDiffMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            HStack(spacing: 1) {
                ForEach(SnapshotDiffFilter.allCases, id: \.self) { item in
                    Button { toggleFilter(item) } label: {
                        HStack(spacing: 3) {
                            Text(filterTitle(item))
                            Text("\(counts[item, default: 0])")
                                .foregroundStyle(.tertiary)
                                .monospacedDigit()
                        }
                        .font(.caption.weight(filter == item ? .semibold : .regular))
                        .foregroundStyle(filter == item ? Color.primary : Color.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(filter == item ? Color(nsColor: .controlBackgroundColor) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))

            Text("变化 ≥").font(.caption).foregroundStyle(.secondary)
            Picker("变化 ≥", selection: bindableState.threshold) {
                ForEach([20_000_000, 100_000_000, 500_000_000, 1_000_000_000, 5_000_000_000], id: \.self) { value in
                    Text(thresholdTitle(Int64(value))).tag(Int64(value))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()

            TextField("搜索路径", text: bindableState.query)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 100, maxWidth: 170)

            Spacer(minLength: 6)
            if mode == .tree {
                Button("全部展开") { expandAll(diff) }.controlSize(.small)
                Button("全部收起") { expanded.removeAll() }.controlSize(.small)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    private func filterTitle(_ filter: SnapshotDiffFilter) -> String {
        switch filter {
        case .all: "全部"
        case .grew: "变大"
        case .shrank: "减少"
        case .added: "新增"
        case .removed: "已消失"
        case .skipped: "未授权跳过"
        }
    }

    private func thresholdTitle(_ value: Int64) -> String {
        switch value {
        case 1_000_000_000: "1 GB"
        case 5_000_000_000: "5 GB"
        default: Format.bytes(value)
        }
    }

    private func toggleFilter(_ item: SnapshotDiffFilter) {
        filter = filter == item && item != .all ? .all : item
    }

    private func filterCounts(_ diff: SnapshotDiff) -> [SnapshotDiffFilter: Int] {
        var result: [SnapshotDiffFilter: Int] = [:]
        let all = diff.nodes.values.filter { $0.path != diff.root && !$0.isUnderSkipped }
        for item in SnapshotDiffFilter.allCases {
            result[item] = all.filter { diff.passes($0, filter: item) && matchesQuery($0) }.count
        }
        return result
    }

    // MARK: - 表格

    @ViewBuilder
    private func table(_ diff: SnapshotDiff) -> some View {
        let roots = shown.roots
        let flat = shown.flat
        if mode == .tree ? roots.isEmpty : flat.isEmpty {
            VStack(spacing: 8) {
                Text(query.isEmpty ? "没有 ≥ \(Format.bytes(threshold)) 的变化" : "没有匹配的路径")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if mode == .tree {
            Table(of: DiffRow.self, sortOrder: bindableState.sortOrder) {
                columns(flat: false)
            } rows: {
                ForEach(roots) { item in
                    if item.children.isEmpty {
                        TableRow(item.row)
                    } else {
                        DisclosureTableRow(item.row, isExpanded: expansionBinding(item.row.id)) {
                            ForEach(descendantRows(item)) { row in
                                TableRow(row)
                            }
                        }
                    }
                }
            }
        } else {
            Table(flat, sortOrder: bindableState.sortOrder) {
                columns(flat: true)
            }
        }
    }

    @TableColumnBuilder<DiffRow, DiffSortComparator>
    private func columns(flat: Bool) -> some TableColumnContent<DiffRow, DiffSortComparator> {
        TableColumn(flat ? "路径" : "目录", sortUsing: DiffSortComparator(.name)) { row in
            nameCell(row, flat: flat)
                .help(row.node.path)
        }
        .width(min: 220, ideal: 330)

        TableColumn("之前", sortUsing: DiffSortComparator(.before, order: .reverse)) { row in
            Text(row.node.before.map(Format.bytes) ?? "—")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .width(88)

        TableColumn("之后", sortUsing: DiffSortComparator(.after, order: .reverse)) { row in
            Text(row.node.isSkipped ? "未授权跳过" : (row.node.after.map(Format.bytes) ?? "—"))
                .font(.callout.monospacedDigit())
                .foregroundStyle(row.node.isSkipped ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .width(96)

        TableColumn("变化", sortUsing: DiffSortComparator(.delta, order: .reverse)) { row in
            changeCell(row)
        }
        .width(min: 210, ideal: 250)

        TableColumn("") { row in
            Button("在磁盘中查看 ›") { model.reveal(inDisk: row.node.path) }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.tint)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .width(120)
    }

    @ViewBuilder
    private func nameCell(_ row: DiffRow, flat: Bool) -> some View {
        HStack(spacing: 5) {
            if !flat, !row.isTopLevel {
                if row.hasChildren {
                    Button {
                        toggleExpanded(row.id)
                    } label: {
                        Image(systemName: isExpanded(row.id) ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                    }
                    .buttonStyle(.plain)
                } else {
                    Color.clear.frame(width: 14, height: 1)
                }
                Color.clear.frame(width: CGFloat(row.depth - 1) * 16)
            }
            Text(flat ? PathUtil.display(row.node.path) : row.node.name)
                .font(.body.weight(row.node.isSkipped ? .regular : .medium))
                .foregroundStyle(row.dim ? .secondary : .primary)
                .strikethrough(row.node.status == .removed)
                .lineLimit(1)
                .truncationMode(.middle)
            statusTags(row)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func statusTags(_ row: DiffRow) -> some View {
        let node = row.node
        if node.isSkipped {
            Button { model.focusPermissionSettings() } label: {
                Tag(text: "未授权跳过", tint: .secondary)
            }
            .buttonStyle(.plain)
            .help("这次扫描没有完全磁盘访问权限，跳过了它；点击去授权")
        } else {
            switch node.status {
            case .added: Tag(text: "新增", tint: .orange)
            case .removed: Tag(text: "已消失")
            case .grew: Tag(text: "变大", tint: .red)
            case .shrank: Tag(text: "减少", tint: .green)
            case .unchanged, .skipped: EmptyView()
            }
            if node.hidden > 0 {
                Button { model.focusPermissionSettings() } label: {
                    Text("另有 \(Format.bytes(node.hidden)) 未授权跳过")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("其中未授权跳过的目录不计入变化；点击去授权")
            }
        }
    }

    @ViewBuilder
    private func changeCell(_ row: DiffRow) -> some View {
        let node = row.node
        if node.isSkipped || node.real == nil {
            Text("—").foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .trailing)
        } else if let real = node.real, real != 0 {
            HStack(spacing: 6) {
                DiffChangeBar(delta: real, maximum: maxBar).frame(width: 78, height: 8)
                Text(signed(real))
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(real > 0 ? Color.red : Color.green)
                if let percent = diff?.percent(for: node) {
                    Text(percent)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle((real > 0 ? Color.red : Color.green).opacity(0.75))
                }
                Spacer(minLength: 0)
            }
        } else {
            Text("—").foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var maxBar: Int64 { shown.maxBar }

    /// 输入变化后重算显示数据：树只在按目录模式下建，平铺列表只在变化来源模式下建。
    private func recompute() {
        guard let diff else {
            shown = DiffPresentation()
            return
        }
        var next = DiffPresentation()
        next.counts = filterCounts(diff)
        if mode == .tree {
            next.roots = visibleRoots(diff)
        } else {
            next.flat = flatRows(diff)
        }
        let values = diff.children(of: diff.root).filter { !$0.isSkipped }.map { abs($0.real ?? 0) }
        next.maxBar = max(1, values.max() ?? 1)
        next.largestGrow = sources(diff, sign: 1).first.map { PathUtil.lastComponent($0.path) }
        next.largestShrink = sources(diff, sign: -1).first.map { PathUtil.lastComponent($0.path) }
        shown = next
    }

    private func refreshQuickTargets() {
        var result: [String: ScanSession] = [:]
        for (title, offset) in [("和上一次", nil), ("1 天前", 86_400), ("7 天前", 7 * 86_400)] as [(String, TimeInterval?)] {
            result[title] = quickFrom(offset)
        }
        quickTargets = result
    }

    // MARK: - 树


    private func visibleRoots(_ diff: SnapshotDiff) -> [DiffTreeItem] {
        sort(diff.children(of: diff.root).compactMap { treeItem($0, diff: diff) })
    }

    private func treeItem(_ node: SnapshotDiffNode, diff: SnapshotDiff) -> DiffTreeItem? {
        let children = sort(diff.children(of: node.path).compactMap { treeItem($0, diff: diff) })
        let selfPasses = diff.passes(node, filter: filter) && matchesQuery(node)
        guard selfPasses || !children.isEmpty else { return nil }
        let row = DiffRow(
            node: node, dim: !selfPasses, depth: node.depth, isTopLevel: node.depth == 1,
            hasChildren: !children.isEmpty, flat: false
        )
        return DiffTreeItem(row: row, children: children)
    }

    private func sort(_ items: [DiffTreeItem]) -> [DiffTreeItem] {
        items.sorted { sortOrder.compare($0.row, $1.row) == .orderedAscending }
    }

    /// DisclosureTableRow 的内容：只展开到用户点开的那一层；根行由它自己的 isExpanded 控制。
    private func descendantRows(_ item: DiffTreeItem) -> [DiffRow] {
        var result: [DiffRow] = []
        let showAll = isSearching
        func walk(_ items: [DiffTreeItem]) {
            for child in items {
                var row = child.row
                row.isTopLevel = false
                result.append(row)
                if showAll || expanded.contains(row.id) { walk(child.children) }
            }
        }
        walk(item.children)
        return result
    }

    private func expansionBinding(_ path: String) -> Binding<Bool> {
        Binding(get: { isExpanded(path) }, set: { toggleExpanded(path, open: $0) })
    }

    private func toggleExpanded(_ path: String, open: Bool? = nil) {
        let shouldOpen = open ?? !expanded.contains(path)
        if shouldOpen { expanded.insert(path) } else { expanded.remove(path) }
    }

    private func expandAll(_ diff: SnapshotDiff) {
        expanded = Set(diff.nodes.values.filter { !$0.isUnderSkipped && $0.path != diff.root }.map(\.path))
    }

    private func defaultExpansion(_ diff: SnapshotDiff) {
        var result = Set<String>()
        for node in diff.nodes.values where !node.isSkipped && !node.isUnderSkipped {
            guard let real = node.real, abs(real) >= 1_000_000_000, node.depth <= 3 else { continue }
            var path = node.path
            while path != diff.root {
                result.insert(path)
                let parent = PathUtil.parent(path)
                if parent == path { break }
                path = parent
            }
        }
        expanded = result
    }

    // MARK: - 来源

    private func flatRows(_ diff: SnapshotDiff) -> [DiffRow] {
        diff.sources(filter: filter)
            .filter { matchesQuery($0) }
            .map { node in
                DiffRow(node: node, dim: false, depth: 0, isTopLevel: true, hasChildren: false, flat: true)
            }
            .sorted { sortOrder.compare($0, $1) == .orderedAscending }
    }

    private func matchesQuery(_ node: SnapshotDiffNode) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty || node.path.lowercased().contains(trimmed)
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isExpanded(_ path: String) -> Bool {
        isSearching || expanded.contains(path)
    }

    // MARK: - 快照选择

    private var rootSessions: [ScanSession] {
        let preferred = model.primaryRoot.flatMap { root in
            model.sessions.contains { $0.root == root } ? root : nil
        }
        let root = preferred ?? model.latestSession?.root
        let filtered = model.sessions.filter { $0.root == root }
        return (filtered.isEmpty ? model.sessions : filtered).sorted { $0.finishedAt > $1.finishedAt }
    }

    private var latestSession: ScanSession? { rootSessions.first }

    private var selectedTo: ScanSession? {
        rootSessions.first { $0.id == toID } ?? (toID == nil ? latestSession : nil)
    }

    private var selectedFrom: ScanSession? {
        rootSessions.first { $0.id == fromID }
    }

    private var toSessions: [ScanSession] {
        rootSessions
    }

    private var fromSessions: [ScanSession] {
        guard let toID else { return rootSessions }
        return rootSessions.filter { $0.id < toID }
    }

    private var loadKey: String {
        "\(fromID ?? -1)|\(toID ?? -1)|\(threshold)|\(model.latestSession?.id ?? 0)"
    }

    private func prepareSelection() {
        guard toID == nil || !rootSessions.contains(where: { $0.id == toID }) else { return }
        guard let latest = latestSession else { return }
        toID = latest.id
        fromID = (try? model.engine?.sessions.previous(of: latest))??.id
    }

    private func quickFrom(_ offset: TimeInterval?) -> ScanSession? {
        guard let to = selectedTo, let sessions = model.engine?.sessions else { return nil }
        if let offset {
            let cutoff = Date().addingTimeInterval(-offset)
            guard let candidate = try? sessions.session(root: to.root, atOrBefore: cutoff), candidate.id < to.id else { return nil }
            return candidate
        }
        return try? sessions.previous(of: to)
    }

    private func load() async {
        guard let from = selectedFrom, let to = selectedTo, from.id < to.id else {
            if toID != nil, selectedTo == nil { diff = nil }
            return
        }
        // 切回这个标签时输入没变：直接用上次算好的结果。
        if diff != nil, state.loadedKey == loadKey { return }
        loadGeneration += 1
        let generation = loadGeneration
        loading = true
        let result = await model.snapshotDiff(from: from, to: to, threshold: threshold)
        guard generation == loadGeneration else { return }
        loading = false
        guard let result else { return }
        diff = result
        state.loadedKey = loadKey
        let key = "\(from.id)-\(to.id)"
        if key != expansionKey {
            defaultExpansion(result)
            expansionKey = key
        }
        recompute()
    }

    private func diffSourceFallback(_ diff: SnapshotDiff) -> ScanSession? {
        rootSessions.first { $0.id != selectedTo?.id }
    }

    private func sessionLabel(_ session: ScanSession) -> String {
        let kind: String
        if session.note?.contains("清理后") == true {
            kind = "清理后"
        } else if session.mode == "full" {
            kind = "全量扫描"
        } else {
            kind = "增量刷新"
        }
        return "\(Self.sessionFormatter.string(from: session.finishedAt)) · \(kind)"
    }

    private func signed(_ value: Int64) -> String {
        if value > 0 { return "+" + Format.bytes(value) }
        if value < 0 { return "−" + Format.bytes(-value) }
        return "—"
    }

    private static let sessionFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()
}

struct DiffRow: Identifiable, Hashable {
    var node: SnapshotDiffNode
    var dim: Bool
    var depth: Int
    var isTopLevel: Bool
    var hasChildren: Bool
    var flat: Bool
    var id: String { node.path }
    var sortName: String { flat ? PathUtil.display(node.path) : node.name }
}

enum DiffSortKey {
    case name, before, after, delta
}

struct DiffSortComparator: SortComparator {
    var key: DiffSortKey
    var order: SortOrder

    init(_ key: DiffSortKey, order: SortOrder = .forward) {
        self.key = key
        self.order = order
    }

    func compare(_ lhs: DiffRow, _ rhs: DiffRow) -> ComparisonResult {
        let left = lhs.node
        let right = rhs.node
        let emptyLeft = isEmpty(left)
        let emptyRight = isEmpty(right)
        if emptyLeft != emptyRight { return emptyLeft ? .orderedDescending : .orderedAscending }
        if emptyLeft { return tie(lhs, rhs) }
        switch key {
        case .name:
            let result = lhs.sortName.localizedStandardCompare(rhs.sortName)
            return order == .reverse ? reversed(result) : result
        case .delta:
            let result = ChangeOrder.compare(left.real, right.real, increasesFirst: order == .reverse)
            if result != .orderedSame {
                // 同组内变化大的在前，和原型一致。
                return result
            }
            if abs(left.real ?? 0) != abs(right.real ?? 0) {
                return abs(left.real ?? 0) > abs(right.real ?? 0) ? .orderedAscending : .orderedDescending
            }
            return tie(lhs, rhs)
        case .before, .after:
            let a = key == .before ? (left.before ?? 0) : (left.after ?? 0)
            let b = key == .before ? (right.before ?? 0) : (right.after ?? 0)
            if a == b { return tie(lhs, rhs) }
            let ascending = a < b
            return (ascending == (order == .forward)) ? .orderedAscending : .orderedDescending
        }
    }

    private func isEmpty(_ node: SnapshotDiffNode) -> Bool {
        switch key {
        case .delta: node.isSkipped || (node.real ?? 0) == 0
        case .before: node.before == nil
        case .after: node.after == nil || node.isSkipped
        case .name: false
        }
    }

    private func tie(_ lhs: DiffRow, _ rhs: DiffRow) -> ComparisonResult {
        if abs(lhs.node.real ?? 0) != abs(rhs.node.real ?? 0) {
            return abs(lhs.node.real ?? 0) > abs(rhs.node.real ?? 0) ? .orderedAscending : .orderedDescending
        }
        let a = lhs.node.after ?? lhs.node.before ?? 0
        let b = rhs.node.after ?? rhs.node.before ?? 0
        if a == b { return .orderedSame }
        return a > b ? .orderedAscending : .orderedDescending
    }

    private func reversed(_ result: ComparisonResult) -> ComparisonResult {
        switch result {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}

private struct DiffChangeBar: View {
    var delta: Int64
    var maximum: Int64

    var body: some View {
        GeometryReader { proxy in
            let half = proxy.size.width / 2
            let width = min(half, Swift.max(1, half * CGFloat(Double(abs(delta)) / Double(Swift.max(maximum, 1)))))
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1)
                    .frame(maxWidth: .infinity, alignment: .center)
                RoundedRectangle(cornerRadius: 2)
                    .fill(delta > 0 ? Color.red.opacity(0.8) : Color.green.opacity(0.8))
                    .frame(width: width)
                    .offset(x: delta > 0 ? half : half - width)
            }
        }
    }
}
