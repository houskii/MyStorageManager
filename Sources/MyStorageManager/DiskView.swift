import MSMCore
import SwiftUI

/// 磁盘表格的列。所有列共用一个比较器类型，`Table` 才能把表头的排序箭头对上。
enum DiskSortKey {
    case name, bytes, share, delta, verdict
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
        case .bytes, .share:
            return number(lhs.bytes, rhs.bytes)
        case .delta:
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

enum DiskSizeFilter: String, CaseIterable, Identifiable {
    case all, mb10, mb100, gb1, gb10

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .all: "不限"
        case .mb10: "≥ 10 MB"
        case .mb100: "≥ 100 MB"
        case .gb1: "≥ 1 GB"
        case .gb10: "≥ 10 GB"
        }
    }

    var barTitle: String {
        self == .all ? "大小" : "大小 " + menuTitle
    }

    func matches(_ bytes: Int64) -> Bool {
        switch self {
        case .all: true
        case .mb10: bytes >= 10_000_000
        case .mb100: bytes >= 100_000_000
        case .gb1: bytes >= 1_000_000_000
        case .gb10: bytes >= 10_000_000_000
        }
    }
}

enum DiskDeltaFilter: String, CaseIterable, Identifiable {
    case all, changed, increased, decreased, new, mb100, gb1

    var id: String { rawValue }

    var menuTitle: String {
        switch self {
        case .all: "不限"
        case .changed: "有变化"
        case .increased: "变大"
        case .decreased: "减少"
        case .new: "新增"
        case .mb100: "变化 ≥ 100 MB"
        case .gb1: "变化 ≥ 1 GB"
        }
    }

    var barTitle: String {
        self == .all ? "增量" : "增量：" + menuTitle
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
        case .new:
            row.isNew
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
        self == .all ? "占比" : "占比 " + menuTitle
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

enum DiskConclusionKind {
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
        self == .all ? "结论" : "结论：" + menuTitle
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
    var isNew: Bool
    /// 这一行本身就是因为权限没扫到的目录：增量列显示「未授权跳过」，排序和筛选按无变化。
    var isSkipped: Bool = false
    /// 其下未授权跳过目录在基准快照里的大小合计。
    var hiddenSkipped: Int64 = 0
    /// 百分比分母：基准快照大小扣掉其中未授权跳过的部分。
    var percentBase: Int64?
    /// 表头排序用：有增量按增量，新出现的按整项大小，其余 0。
    var deltaSortKey: Int64 {
        if isSkipped { return 0 }
        if let delta { return delta }
        return isNew ? bytes : 0
    }
    /// 结论列对应的金额，由视图在排序前填好。
    var verdictScore: Int64 = 0
    /// 是否有结论（AI、规则、包含的可清理项或自定义清理项），由视图在排序前填好。
    var hasVerdict: Bool = false
}

struct DiskBreadcrumb: Identifiable, Hashable {
    var id: String { path }
    var path: String
    var node: CachedNode
}

struct DiskListing {
    var path: String
    var node: CachedNode
    var lineage: [DiskBreadcrumb]
    var rows: [DiskRow]
    var otherFiles: (bytes: Int64, count: Int64)
    var scanAt: Date?
    var rootPath: String
    var rootNode: CachedNode
    var composition: [DiskCompositionItem]
}

/// 磁盘组成条的一项。path 为 nil 的项（其他、扫描范围之外、可用空间）不可点击。
struct DiskCompositionItem: Identifiable, Hashable {
    var id: String
    var path: String?
    var label: String
    var bytes: Int64
}

/// 「磁盘」页：路径行、固定状态区、组成条、可清理栏、仓库信息、表格和右侧检查器。
struct DiskView: View {
    @Environment(AppModel.self) private var model
    @State private var listing: DiskListing?
    @State private var pendingPlan: CleanupPlan?

    var body: some View {
        VStack(spacing: 0) {
            navrow
            DiskStatusBar(listing: listing)
                .padding(.horizontal, 16)
            if model.roots.isEmpty {
                EmptyState(
                    symbol: "internaldrive",
                    title: "还没有扫描缓存",
                    message: "",
                    action: model.isScanning ? nil : ("扫描整个磁盘", { model.scan() })
                )
            } else if let listing {
                DiskCompositionBar(
                    volume: model.volume,
                    rootNode: listing.rootNode,
                    items: listing.composition
                ) { path in
                    model.navigate(path: path)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                CleanableBar(scope: listing.path)
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                Divider()
                    .padding(.top, 10)

                HStack(spacing: 0) {
                    tableArea(listing)
                        .frame(minWidth: 420, maxWidth: .infinity)

                    Divider()

                    InspectorView(listing: listing)
                        .frame(width: 340)
                }
            } else {
                EmptyState(
                    symbol: "questionmark.folder",
                    title: "\(PathUtil.display(model.browserPath)) 不在扫描缓存里",
                    message: "",
                    action: model.isScanning ? nil : ("扫描这个路径", { model.scan(path: model.browserPath) })
                )
            }
        }
        .task(id: "\(model.browserPath)|\(model.lastOutcome?.session?.id ?? 0)|\(model.runs.first?.id ?? 0)|\(model.baselineSession?.id ?? 0)|\(model.baselineEntries.count)|\(model.skippedPaths.count)") {
            await load()
        }
        .task(id: "\(model.browserPath)|\(model.inventory?.generatedAt.timeIntervalSince1970 ?? 0)") {
            model.loadGitStatuses(for: model.browserPath)
        }
        .sheet(item: Binding(get: { pendingPlan.map(PlanBox.init) }, set: { pendingPlan = $0?.plan })) { box in
            PlanConfirmSheet(plan: box.plan)
        }
    }

    // MARK: - 路径行

    private var navrow: some View {
        HStack(spacing: 8) {
            Button { model.goBack() } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(NavArrowButtonStyle())
            .disabled(!model.canGoBack)
            .help("返回 ⌘[")

            Button { model.goForward() } label: {
                Image(systemName: "chevron.right")
            }
            .buttonStyle(NavArrowButtonStyle())
            .disabled(!model.canGoForward)
            .help("前进 ⌘]")

            if let listing {
                Breadcrumb(listing: listing) { model.navigate(path: $0) }
            } else {
                Text(PathUtil.display(model.browserPath))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if listing != nil {
                Button("上一级") { model.goUp() }
                    .disabled(model.primaryRoot != nil && listing?.path == model.primaryRoot)
                Button("刷新此目录") {
                    model.scan(path: listing?.path ?? model.browserPath)
                }
                .disabled(model.isScanning)
                .help("只重读上次扫描以来变化过的目录")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    // MARK: - 表格与已选栏

    private var selection: Binding<Set<String>> {
        Binding(get: { model.diskSelection }, set: { model.diskSelection = $0 })
    }

    private var sortOrder: Binding<[DiskSortComparator]> {
        Binding(get: { model.diskSortOrder }, set: { model.diskSortOrder = $0 })
    }

    private func tableArea(_ listing: DiskListing) -> some View {
        let folders = model.ruleFolders
        let filtered = filteredRows(listing.rows, listing: listing, folders: folders)
        let rows = sortedRows(filtered, folders: folders)
        let visiblePaths = Set(rows.map(\.path))
        return VStack(spacing: 0) {
            if let repo = model.repository(containing: listing.path) {
                RepoStrip(repo: repo)
            }
            DiskFilterBar(shown: rows.count, total: listing.rows.count)
            if rows.isEmpty, model.diskFilter.isActive {
                VStack(spacing: 10) {
                    Text("没有符合筛选条件的项")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("清除筛选") { model.diskFilter = DiskFilter() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(rows, selection: selection, sortOrder: sortOrder) {
                    TableColumn("名称 ?", sortUsing: DiskSortComparator(.name)) { row in
                        nameCell(row, in: listing)
                            .help("""
                            名字后面的 git 标签
                            git / worktree：这是一个仓库或 worktree，后面跟状态（有修改 / 干净）和未推送数。
                            仓库里的子项：有修改 N、未跟踪、已忽略、仓库数据；已跟踪的不显示。
                            """)
                    }
                    .width(min: 150, ideal: 260)

                    TableColumn("大小", sortUsing: DiskSortComparator(.bytes, order: .reverse)) { row in
                        Text(Format.bytes(row.bytes))
                            .font(.body.weight(.semibold).monospacedDigit())
                            .padding(.vertical, 5)
                    }
                    .width(84)

                    TableColumn("占当前目录", sortUsing: DiskSortComparator(.share, order: .reverse)) { row in
                        HStack(spacing: 6) {
                            ShareBar(part: row.bytes, whole: listing.node.totalBytes).frame(width: 58, height: 8)
                            Text(Format.percent(row.bytes, of: listing.node.totalBytes))
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 5)
                    }
                    .width(112)

                    TableColumn("较上次快照增量 ?", sortUsing: DiskSortComparator(.delta, order: .reverse)) { row in
                        deltaCell(row: row, listing: listing).help(deltaHelp)
                    }
                    .width(min: 150, ideal: 160)

                    TableColumn("结论", sortUsing: DiskSortComparator(.verdict, order: .reverse)) { row in
                        verdictCell(row: row, folders: folders).padding(.vertical, 5)
                    }
                    .width(min: 100, ideal: 132)

                    TableColumn("") { row in
                        if row.isDirectory {
                            Button { model.navigate(path: row.path) } label: {
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("进入")
                        }
                    }
                    .width(40)
                }
                .contextMenu(forSelectionType: String.self) { paths in
                    contextMenu(paths: paths, listing: listing)
                } primaryAction: { paths in
                    guard let path = paths.first,
                          let row = listing.rows.first(where: { $0.path == path }), row.isDirectory else { return }
                    model.navigate(path: path)
                }
                .onKeyPress(.escape) {
                    model.diskSelection.removeAll()
                    return .handled
                }
                .onKeyPress(.return) {
                    guard model.diskSelection.count == 1, let path = model.diskSelection.first,
                          let row = listing.rows.first(where: { $0.path == path }), row.isDirectory else { return .ignored }
                    model.navigate(path: path)
                    return .handled
                }
            }

            SelectedBar(listing: listing, rows: rows) { plan in pendingPlan = plan }
        }
        .onAppear {
            model.diskSelection.formIntersection(visiblePaths)
        }
        .onChange(of: visiblePaths) { _, paths in
            // 筛掉的行不能还留在选中里，否则清理和 AI 分析会作用到看不见的项。
            model.diskSelection.formIntersection(paths)
        }
    }

    /// 先按当前筛选条件过滤，判断口径和表格里显示的值一致。
    private func filteredRows(_ rows: [DiskRow], listing: DiskListing, folders: [CleanupFolder]) -> [DiskRow] {
        let filter = model.diskFilter
        guard filter.isActive else { return rows }
        return rows.filter { row in
            filter.size.matches(row.bytes)
                && filter.delta.matches(row)
                && filter.share.matches(row.bytes, of: listing.node.totalBytes)
                && filter.conclusion.matches(conclusionKind(for: row, folders: folders))
        }
    }

    /// 排序前把结论金额和「有没有结论」填好，按表头排序并补上大小降序兜底。
    private func sortedRows(_ rows: [DiskRow], folders: [CleanupFolder]) -> [DiskRow] {
        var scored = rows
        for index in scored.indices {
            scored[index].verdictScore = verdictScore(for: scored[index], folders: folders)
            scored[index].hasVerdict = conclusionKind(for: scored[index], folders: folders) != .none
        }
        var comparators = model.diskSortOrder
        comparators.append(DiskSortComparator(.bytes, order: .reverse))
        return scored.sorted(using: comparators)
    }

    /// 和「结论」列显示的内容同一套判断，供筛选和排序共用。
    private func conclusionKind(for row: DiskRow, folders: [CleanupFolder]) -> DiskConclusionKind {
        if let result = model.aiResults[row.path] {
            switch result.reply.verdict {
            case .delete: return .aiDelete
            case .review: return .aiReview
            case .keep, .forbid: return .aiKeep
            }
        }
        if model.isCustom(row.path) { return .custom }
        if folders.contains(where: { $0.path == row.path }) { return .rule }
        if folders.contains(where: { PathUtil.isAncestor(row.path, of: $0.path) }) { return .nested }
        return .none
    }

    /// 结论列显示的金额：AI 建议删除、自定义清理项、规则命中和包含的可清理项。
    private func verdictScore(for row: DiskRow, folders: [CleanupFolder]) -> Int64 {
        if let result = model.aiResults[row.path] {
            return result.reply.verdict == .delete ? row.bytes : 0
        }
        if model.isCustom(row.path) { return row.bytes }
        if let folder = folders.first(where: { $0.path == row.path }) {
            return model.defaultBytes(of: folder)
        }
        return folders
            .filter { PathUtil.isAncestor(row.path, of: $0.path) }
            .reduce(0) { $0 + model.defaultBytes(of: $1) }
    }

    @ViewBuilder
    private func nameCell(_ row: DiskRow, in listing: DiskListing) -> some View {
        HStack(spacing: 6) {
            Image(systemName: row.isDirectory ? "folder.fill" : "doc")
                .font(.body)
                .foregroundStyle(row.isDirectory ? Color.accentColor : Color.secondary)
            Text(row.name)
                .font(.body.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            gitTags(row: row, directory: listing.path)
            if row.flags.contains(.skipped) {
                if row.path == "/System/Volumes" {
                    Tag(text: "其他卷")
                } else if model.config.privacySkipPaths.map(PathUtil.normalize).contains(PathUtil.normalize(row.path)) {
                    PermissionSkipTag { model.focusPermissionSettings() }
                } else {
                    Tag(text: "已跳过")
                }
            }
            if row.flags.contains(.denied) { Tag(text: "无权限", tint: .red) }
        }
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func gitTags(row: DiskRow, directory: String) -> some View {
        if let repo = model.repository(containing: row.path), repo.worktree.path == row.path {
            Tag(text: repo.worktree.isMain ? "git" : "worktree", tint: .purple)
            let dirty = repo.worktree.modifiedCount + repo.worktree.untrackedCount > 0
            Tag(text: dirty ? "有修改" : "干净", tint: dirty ? .orange : .green)
            if let unpushed = repo.clone.unpushedCommits, unpushed > 0 {
                Tag(text: "\(unpushed) 未推送", tint: .orange)
            }
        } else if let status = model.gitStatus(for: row.path, in: directory) {
            GitStatusTag(status: status)
        } else if row.name == ".git", model.repository(containing: row.path) != nil {
            Tag(text: "仓库数据", tint: .secondary)
        }
    }

    @ViewBuilder
    private func deltaCell(row: DiskRow, listing: DiskListing) -> some View {
        if model.baselineSession == nil {
            Text("—").foregroundStyle(.tertiary).help("还没有可比较的快照")
        } else if row.isSkipped {
            Button { model.focusPermissionSettings() } label: {
                Text("未授权跳过")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("这次扫描没有完全磁盘访问权限，跳过了它；点击去授权")
        } else if let delta = row.delta {
            let tint = delta > 0 ? Color.red : (delta < 0 ? Color.green : Color.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(deltaText(delta))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                if row.isNew { Tag(text: "新", tint: .orange) }
                // 相对上次快照的幅度，跟在绝对值后面。
                if let percent = Format.changePercent(delta, from: row.percentBase) {
                    Text(percent)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(tint.opacity(0.75))
                }
                if row.hiddenSkipped > 0 {
                    Button { model.focusPermissionSettings() } label: {
                        Text("另有 \(Format.bytes(row.hiddenSkipped)) 未授权跳过")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .lineLimit(1)
            .help("和 \(model.baselineLabel) 的快照比")
        } else {
            Text("—")
                .foregroundStyle(.tertiary)
                .help(row.bytes < model.config.snapshotMinBytes ? "小于 \(Format.bytes(model.config.snapshotMinBytes))，快照不记录" : "和上次比变化不到 1 MB")
        }
    }

    @ViewBuilder
    private func verdictCell(row: DiskRow, folders: [CleanupFolder]) -> some View {
        if let result = model.aiResults[row.path] {
            VerdictTag(verdict: result.reply.verdict)
                .help(result.reply.summary)
        } else if model.isCustom(row.path) {
            Tag(text: "自定义清理项", tint: .orange)
        } else if let folder = folders.first(where: { $0.path == row.path }) {
            Tag(text: "可清理 \(Format.bytes(model.defaultBytes(of: folder)))", tint: .blue)
                .help("\(folder.ruleTitle)\(folder.note.map { " · \($0)" } ?? "")")
        } else {
            let nested = folders.filter { PathUtil.isAncestor(row.path, of: $0.path) }
            if nested.isEmpty {
                Text("")
            } else {
                Tag(text: "含可清理 \(Format.bytes(nested.reduce(0) { $0 + model.defaultBytes(of: $1) }))", tint: .blue)
                    .help(nested.prefix(3).map(\.ruleTitle).joined(separator: "、"))
            }
        }
    }

    private var deltaHelp: String {
        """
        和 \(model.baselineLabel) 的快照比，在状态栏里可以切换。
        +1.2 GB +4.5% 变大　−1.2 GB −4.5% 变小（百分比相对上次快照的大小）
        未授权跳过的目录不计入变化；父目录会扣掉这部分，并标出「另有 X 未授权跳过」
        新：上次快照里没有，现在 ≥ \(Format.bytes(model.config.snapshotMinBytes))
        —：小于快照阈值，或变化不到 1 MB
        """
    }

    private func deltaText(_ value: Int64) -> String {
        if value > 0 { return "+" + Format.bytes(value) }
        if value < 0 { return "−" + Format.bytes(-value) }
        return "—"
    }

    @ViewBuilder
    private func contextMenu(paths: Set<String>, listing: DiskListing) -> some View {
        let targets = paths.isEmpty ? model.diskSelection : paths
        let rows = listing.rows.filter { targets.contains($0.path) }
        if !rows.isEmpty {
            if rows.count == 1, rows[0].isDirectory {
                Button("打开") { model.navigate(path: rows[0].path) }
                Divider()
            }
            Button(rows.count > 1 ? "AI 分析（\(rows.count) 项）" : "AI 分析") {
                rows.forEach { model.analyze(path: $0.path) }
            }
            Button(rows.count > 1 ? "复制 \(rows.count) 个路径" : "复制路径") {
                model.copy(rows.map(\.path).joined(separator: "\n"))
            }
            Button(rows.count > 1 ? "在 Finder 中显示（\(rows.count) 项）" : "在 Finder 中显示") {
                rows.forEach { model.reveal($0.path) }
            }
            let allCustom = rows.allSatisfy { model.isCustom($0.path) }
            Button(allCustom ? "移出自定义清理项" : "加入自定义清理项") {
                rows.forEach { model.toggleCustom($0.path) }
            }
            Divider()
            Button(rows.count > 1 ? "清理 \(rows.count) 项（整个文件夹）…" : "清理（整个文件夹）…") {
                pendingPlan = wholePlan(rows, title: "磁盘手动清理")
            }
        }
    }

    private func wholePlan(_ rows: [DiskRow], title: String) -> CleanupPlan {
        CleanupPlan(title: title, items: rows.map { row in
            PlanItem(
                id: "path:" + row.path, title: row.name, ruleID: model.customRule(for: row.path)?.id,
                action: .removePath(row.path), estimatedBytes: row.bytes, risk: .review,
                reason: "在磁盘页手动选择", alwaysDelete: false
            )
        })
    }

    // MARK: - 加载

    private func load() async {
        guard let reader = model.reader else { return }
        let path = PathUtil.normalize(model.browserPath)
        let baseline = model.baselineEntries
        let hasBaseline = model.baselineSession != nil
        let threshold = model.config.snapshotMinBytes
        let beforeSkips = baseline.compactMapValues { $0.skipped ? $0.bytes : nil }
        let skippedUnion = Set(beforeSkips.keys).union(model.skippedPaths)
        // 跳过集合里每个路径的旧大小都取基准快照：这次才被跳过的目录（如 ~/Library/Containers）
        // 在基准里是正常扫到的，旧大小不能当 0，否则扣减量也是 0，父目录照样显示成大幅减少。
        let beforeSizes = Dictionary(uniqueKeysWithValues: skippedUnion.compactMap { path in
            baseline[path].map { (path, $0.bytes) }
        })
        let skippedSizes = model.skippedSizes
        let result: DiskListing? = await Task.detached {
            // 上一次跳过、这次授权后已经能读到大小的目录，也要按这次的大小算 delta。
            var afterSkips = skippedSizes
            for path in beforeSkips.keys where afterSkips[path] == nil {
                if let node = try? reader.node(path: path) { afterSkips[path] = node.totalBytes }
            }
            let adjustment = SkippedAdjustment(skipped: skippedUnion, before: beforeSizes, after: afterSkips)
            guard let id = try? reader.nodeID(for: path), let node = try? reader.node(id: id) else { return nil }
            let chain = (try? reader.lineage(of: id)) ?? []
            var lineage: [DiskBreadcrumb] = []
            var current = ""
            for (index, item) in chain.enumerated() {
                current = index == 0 ? item.name : PathUtil.join(current, item.name)
                lineage.append(DiskBreadcrumb(path: current, node: item))
            }
            let cachedChildren = (try? reader.children(of: id, limit: 5000)) ?? []
            var rows = cachedChildren.map { child in
                let childPath = PathUtil.join(path, child.name)
                let previousBytes = baseline[childPath]?.bytes
                let skipped = adjustment.paths.contains(childPath)
                let real = skipped ? nil : (child.totalBytes - (previousBytes ?? 0) - adjustment.adjustment(for: childPath))
                return DiskRow(
                    path: childPath, name: child.name, bytes: child.totalBytes, files: child.totalFiles, dirs: child.totalDirs,
                    newest: child.newest, isDirectory: true, flags: child.nodeFlags,
                    previousBytes: previousBytes, delta: hasBaseline ? real : nil,
                    isNew: !skipped && hasBaseline && previousBytes == nil && child.totalBytes >= threshold,
                    isSkipped: skipped, hiddenSkipped: adjustment.hidden(under: childPath),
                    percentBase: adjustment.percentBase(path: childPath, before: previousBytes)
                )
            }
            let big = (try? reader.bigFiles(of: id)) ?? []
            rows += big.map { file in
                let childPath = PathUtil.join(path, file.name)
                let previousBytes = baseline[childPath]?.bytes
                let real = file.bytes - (previousBytes ?? 0) - adjustment.adjustment(for: childPath)
                return DiskRow(
                    path: childPath, name: file.name, bytes: file.bytes, files: 1, dirs: 0,
                    newest: file.modified, isDirectory: false, flags: [],
                    previousBytes: previousBytes, delta: hasBaseline ? real : nil,
                    isNew: hasBaseline && previousBytes == nil && file.bytes >= threshold,
                    percentBase: adjustment.percentBase(path: childPath, before: previousBytes)
                )
            }
            rows.sort { $0.bytes > $1.bytes }
            let root = try? reader.root(containing: path)
            let rootNode = root.flatMap { try? reader.node(id: $0.node) } ?? node
            let composition = Self.composition(root: rootNode, rootPath: root?.path ?? path, reader: reader)
            return DiskListing(
                path: path, node: node, lineage: lineage, rows: rows,
                otherFiles: (node.ownBytes - big.reduce(0) { $0 + $1.bytes }, node.ownFiles - Int64(big.count)),
                scanAt: root?.scanAt, rootPath: root?.path ?? path,
                rootNode: rootNode, composition: composition
            )
        }.value
        listing = result
        if let result {
            let paths = Set(result.rows.map(\.path))
            model.diskSelection = model.diskSelection.filter { paths.contains($0) }
        } else {
            model.diskSelection.removeAll()
        }
    }

    nonisolated private static func composition(root: CachedNode, rootPath: String, reader: TreeCache) -> [DiskCompositionItem] {
        struct Item {
            var id: String
            var path: String
            var label: String
            var bytes: Int64
            var node: CachedNode?
        }

        let threshold = Double(root.totalBytes) * 0.4
        var items: [Item] = []
        for child in (try? reader.children(of: root.id)) ?? [] {
            let childPath = PathUtil.join(rootPath, child.name)
            items.append(Item(
                id: childPath, path: childPath, label: PathUtil.display(childPath),
                bytes: child.totalBytes, node: child
            ))
        }
        if root.ownBytes > 0 {
            items.append(Item(
                id: rootPath + "#own", path: rootPath, label: PathUtil.display(rootPath) + " 其他",
                bytes: root.ownBytes, node: nil
            ))
        }

        var depth = 0
        while depth < 4 {
            var expanded = false
            var next: [Item] = []
            for item in items {
                guard let node = item.node, Double(item.bytes) > threshold else {
                    next.append(item)
                    continue
                }
                let children = (try? reader.children(of: node.id)) ?? []
                guard !children.isEmpty else {
                    next.append(item)
                    continue
                }
                expanded = true
                for child in children {
                    let childPath = PathUtil.join(item.path, child.name)
                    next.append(Item(
                        id: childPath, path: childPath, label: PathUtil.display(childPath),
                        bytes: child.totalBytes, node: child
                    ))
                }
                if node.ownBytes > 0 {
                    next.append(Item(
                        id: item.path + "#own", path: item.path, label: PathUtil.display(item.path) + " 其他",
                        bytes: node.ownBytes, node: nil
                    ))
                }
            }
            items = next
            depth += 1
            if !expanded { break }
        }

        let sorted = items.sorted { $0.bytes > $1.bytes }
        var result = sorted.prefix(8).map { item in
            DiskCompositionItem(id: item.id, path: item.path, label: item.label, bytes: item.bytes)
        }
        let rest = sorted.dropFirst(8).reduce(Int64(0)) { $0 + $1.bytes }
        if rest > 0 {
            result.append(DiskCompositionItem(id: "other", path: nil, label: "其他", bytes: rest))
        }
        return result
    }
}

// MARK: - 路径

struct Breadcrumb: View {
    var listing: DiskListing
    var open: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(listing.lineage.enumerated()), id: \.offset) { index, item in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    let current = index == listing.lineage.count - 1
                    Crumb(
                        label: item.path == "/" ? "/" : (item.path == PathUtil.home ? "~" : item.node.name),
                        size: Format.bytes(item.node.totalBytes),
                        current: current
                    ) {
                        if !current { open(item.path) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Crumb: View {
    var label: String
    var size: String
    var current: Bool
    var action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.callout.weight(current ? .bold : .medium))
                    .foregroundStyle(current ? Color.primary : Color.accentColor)
                    .lineLimit(1)
                Text(size)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(hovered && !current ? Color.accentColor.opacity(0.09) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(hovered && !current ? Color.accentColor.opacity(0.25) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(current)
        .onHover { hovered = $0 }
    }
}

// MARK: - 状态区

private struct DiskStatusBar: View {
    @Environment(AppModel.self) private var model
    var listing: DiskListing?

    private enum Kind { case idle, scan, clean, done }

    var body: some View {
        let kind = currentKind
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Text(title(kind))
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                right(kind)
            }
            .frame(height: 18)

            progressBar(kind)
                .frame(height: 8)

            HStack(spacing: 4) {
                sub(kind)
                Spacer(minLength: 0)
            }
            .frame(height: 16)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(height: 64)
        .background(background(kind), in: RoundedRectangle(cornerRadius: 10))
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
        case .done: Color.green.opacity(0.15)
        }
    }

    private func title(_ kind: Kind) -> String {
        switch kind {
        case .idle:
            let root = listing?.rootPath ?? model.primaryRoot ?? "/"
            let where_ = root == "/" ? "整个磁盘（/）" : PathUtil.display(root)
            let at = listing?.scanAt.map { "缓存于 \(Format.relative($0))" } ?? "还没有扫描缓存"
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
                return "清理完成：释放 \(Format.bytes(result.run.removedBytes))（\(folders) 个文件夹）"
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
                        Text("已释放 \(Format.bytes(progress.bytesDone)) / \(Format.bytes(progress.bytesTotal))")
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
            RoundedRectangle(cornerRadius: 4).fill(Color.green)
        }
    }

    @ViewBuilder
    private func sub(_ kind: Kind) -> some View {
        switch kind {
        case .idle:
            HStack(spacing: 2) {
                Text("“较上次快照增量”= 和")
                Menu {
                    ForEach(BaselineChoice.allCases) { choice in
                        Button {
                            model.setBaseline(choice)
                        } label: {
                            if let session = model.baselineCandidates[choice] {
                                Text("\(choice.title)（\(Format.dateTime(session.finishedAt))）")
                            } else {
                                Text("\(choice.title)（没有快照）")
                            }
                        }
                        .disabled(model.baselineCandidates[choice] == nil)
                    }
                } label: {
                    Text("\(model.baselineLabel) ▾")
                        .foregroundStyle(.tint)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Text("的快照比")
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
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

// MARK: - 仓库信息

private struct RepoStrip: View {
    @Environment(AppModel.self) private var model
    var repo: AppModel.RepositoryContext

    var body: some View {
        let worktree = repo.worktree
        let clone = repo.clone
        HStack(spacing: 10) {
            Text("\(worktree.isMain ? "Git 仓库" : "Git worktree") \(PathUtil.lastComponent(worktree.path))")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.purple)
            Text("分支 \(worktree.branch ?? "detached") · \(clone.remoteURL ?? "无远端")")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Tag(
                text: worktree.modifiedCount > 0 ? "\(worktree.modifiedCount) 处未提交修改" : "无未提交修改",
                tint: worktree.modifiedCount > 0 ? .orange : .green
            )
            if worktree.untrackedCount > 0 {
                Tag(text: "\(worktree.untrackedCount) 个未跟踪", tint: .blue)
            }
            if clone.remoteURL == nil {
                Tag(text: "无远端")
            } else if let unpushed = clone.unpushedCommits {
                Tag(text: unpushed > 0 ? "\(unpushed) 个未推送" : "已全部推送", tint: unpushed > 0 ? .orange : .green)
            }
            Text("最近活动 \(Format.relative(epoch: worktree.lastActivity))")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("在 Git 页查看 ›") { model.focusGit(worktree: worktree.path) }
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.purple.opacity(0.12))
        .overlay(alignment: .bottom) { Divider() }
    }
}

// MARK: - 组成条

struct DiskCompositionBar: View {
    var volume: VolumeInfo
    var rootNode: CachedNode
    var items: [DiskCompositionItem]
    var open: (String) -> Void

    private struct Segment: Identifiable {
        var id: String
        var label: String
        var bytes: Int64
        var color: Color
        var path: String?
    }

    var body: some View {
        let outside = max(0, volume.used - rootNode.totalBytes)
        let free = max(0, volume.free)
        let total = max(volume.total, rootNode.totalBytes + outside)
        var segments: [Segment] = items.enumerated().map { index, item in
            Segment(
                id: item.id, label: item.label, bytes: item.bytes,
                color: item.id == "other" ? .gray.opacity(0.55) : SegmentBar.palette[index % SegmentBar.palette.count],
                path: item.path
            )
        }
        if outside > 0 {
            segments.append(Segment(id: "outside", label: "系统卷、APFS 快照与无权限读取的部分", bytes: outside, color: .secondary.opacity(0.35), path: nil))
        }
        if free > 0 {
            segments.append(Segment(id: "free", label: "可用空间", bytes: free, color: Color(nsColor: .quaternaryLabelColor).opacity(0.35), path: nil))
        }

        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                if free > 0 {
                    HStack(spacing: 0) {
                        Spacer(minLength: 0)
                        Text("可用 \(Format.bytes(free)) · \(Format.percent(free, of: total))")
                            .font(.callout.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Color.green)
                            .lineLimit(1)
                    }
                }

                GeometryReader { proxy in
                    HStack(spacing: 1) {
                        ForEach(segments) { segment in
                            let width = max(segment.bytes > 0 ? 2 : 0, proxy.size.width * CGFloat(Double(segment.bytes) / Double(max(total, 1))))
                            if segment.id == "free" {
                                FreeSpaceSegment(bytes: segment.bytes, width: width)
                                    .frame(width: width)
                                    .help("\(segment.label) \(Format.bytes(segment.bytes))")
                            } else {
                                Rectangle()
                                    .fill(segment.color)
                                    .frame(width: width)
                                    .help("\(segment.label) \(Format.bytes(segment.bytes))")
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
                .frame(height: 22)
            }

            WrapLayout(spacing: 14, lineSpacing: 6) {
                if free > 0 { freeLegend(bytes: free, total: total) }
                ForEach(segments.filter { $0.id != "free" }) { segment in
                    if let path = segment.path {
                        Button { open(path) } label: {
                            legend(segment, total: total)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("进入 \(PathUtil.display(path))")
                    } else {
                        legend(segment, total: total)
                    }
                }
            }
        }
    }

    private func legend(_ segment: Segment, total: Int64) -> some View {
        HStack(spacing: 5) {
            Circle().fill(segment.color).frame(width: 7, height: 7)
            Text("\(segment.label) \(Format.bytes(segment.bytes)) · \(Format.percent(segment.bytes, of: total))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// 可用空间排在图例最前面：和组成条里一样用绿色斜纹，文字加粗，先看到还剩多少。
    private func freeLegend(bytes: Int64, total: Int64) -> some View {
        HStack(spacing: 5) {
            FreeStripeFill()
                .frame(width: 10, height: 10)
                .clipShape(RoundedRectangle(cornerRadius: 2))
            Text("可用空间 \(Format.bytes(bytes)) · \(Format.percent(bytes, of: total))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
    }
}

/// 45° 绿色斜纹：可用空间的底色和斜线都不写死明暗，深浅色外观下都够清楚。
private struct FreeStripeFill: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color.green.opacity(0.18)))
            let lineWidth: CGFloat = 3
            let step: CGFloat = 10
            var path = Path()
            var x = -size.height
            while x < size.width + size.height {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += step
            }
            context.stroke(path, with: .color(Color.green.opacity(0.55)), lineWidth: lineWidth)
        }
    }
}

/// 可用空间这一段：斜纹底，宽到能放下时在段内居中写剩余量。
private struct FreeSpaceSegment: View {
    var bytes: Int64
    var width: CGFloat

    var body: some View {
        ZStack {
            FreeStripeFill()
            if width >= 90 {
                Text("可用 \(Format.bytes(bytes))")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Color.green)
                    .lineLimit(1)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - 可清理栏

private struct CleanableBar: View {
    @Environment(AppModel.self) private var model
    var scope: String

    var body: some View {
        let summary = model.cleanable(under: scope)
        let total = summary.total
        HStack(spacing: 10) {
            if model.evaluations.isEmpty {
                Text(model.isEvaluating ? "正在评估清理规则…" : "还没有评估清理规则")
                    .font(.body)
                    .foregroundStyle(.secondary)
                if model.isEvaluating { ProgressView().controlSize(.small) }
                Spacer(minLength: 8)
                Button("评估规则") { model.evaluateRules() }
                    .disabled(model.isEvaluating)
            } else if total == 0, summary.customItems == 0, summary.commandRules == 0 {
                Text("\(PathUtil.display(scope)) 下没有规则或 AI 建议可清理的内容")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
            } else {
                Text("可清理 \(Format.bytes(total))")
                    .font(.title3.weight(.bold).monospacedDigit())
                Text("\(PathUtil.display(scope)) 下 · \(detail(summary))")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button("查看清理范围…") { model.openCleanup(scope: scope) }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }

    private func detail(_ summary: AppModel.Cleanable) -> String {
        var parts: [String] = []
        if summary.safeItems > 0 { parts.append("默认勾选 \(summary.safeItems) 个文件夹 \(Format.bytes(summary.safeBytes))") }
        if summary.reviewItems > 0 { parts.append("需确认 \(summary.reviewItems) 个 \(Format.bytes(summary.reviewBytes))") }
        if summary.customItems > 0 { parts.append("自定义 \(summary.customItems) 个") }
        if summary.commandRules > 0 { parts.append("官方命令 \(summary.commandRules) 条") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 筛选栏

/// 磁盘表格上方的筛选栏：大小、增量、占比、结论。
private struct DiskFilterBar: View {
    @Environment(AppModel.self) private var model
    var shown: Int
    var total: Int

    var body: some View {
        HStack(spacing: 8) {
            Menu { sizeMenu } label: {
                filterLabel(model.diskFilter.size.barTitle, active: model.diskFilter.size != .all)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Menu { deltaMenu } label: {
                filterLabel(model.diskFilter.delta.barTitle, active: model.diskFilter.delta != .all)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Menu { shareMenu } label: {
                filterLabel(model.diskFilter.share.barTitle, active: model.diskFilter.share != .all)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Menu { conclusionMenu } label: {
                filterLabel(model.diskFilter.conclusion.barTitle, active: model.diskFilter.conclusion != .all)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            Spacer(minLength: 8)

            if model.diskFilter.isActive {
                Text("显示 \(shown) / \(total) 项")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("清除筛选") { model.diskFilter = DiskFilter() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .overlay(alignment: .bottom) { Divider() }
    }

    @ViewBuilder
    private var sizeMenu: some View {
        ForEach(DiskSizeFilter.allCases) { option in
            optionButton(option.menuTitle, selected: model.diskFilter.size == option) {
                model.diskFilter.size = option
            }
        }
    }

    @ViewBuilder
    private var deltaMenu: some View {
        ForEach(DiskDeltaFilter.allCases) { option in
            optionButton(option.menuTitle, selected: model.diskFilter.delta == option) {
                model.diskFilter.delta = option
            }
        }
    }

    @ViewBuilder
    private var shareMenu: some View {
        ForEach(DiskShareFilter.allCases) { option in
            optionButton(option.menuTitle, selected: model.diskFilter.share == option) {
                model.diskFilter.share = option
            }
        }
    }

    @ViewBuilder
    private var conclusionMenu: some View {
        ForEach(DiskConclusionFilter.allCases) { option in
            optionButton(option.menuTitle, selected: model.diskFilter.conclusion == option) {
                model.diskFilter.conclusion = option
            }
        }
    }

    private func optionButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }

    private func filterLabel(_ title: String, active: Bool) -> some View {
        HStack(spacing: 3) {
            Text(title).lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
        }
        .font(.system(size: 12))
        .foregroundStyle(active ? Color.accentColor : Color.secondary)
        .padding(.horizontal, 7)
        .frame(height: 24)
        .background(active ? Color.accentColor.opacity(0.14) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(active ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.12))
        )
        .contentShape(Rectangle())
        .fixedSize()
    }
}

// MARK: - 已选栏

private struct SelectedBar: View {
    @Environment(AppModel.self) private var model

    /// 小标签按内容定宽，名字太长在中间截断。
    static func chipName(_ name: String) -> String {
        name.count <= 20 ? name : String(name.prefix(9)) + "…" + String(name.suffix(9))
    }
    var listing: DiskListing
    var rows: [DiskRow]
    var openPlan: (CleanupPlan) -> Void

    var body: some View {
        let selected = rows.filter { model.diskSelection.contains($0.path) }
        let total = selected.reduce(0) { $0 + $1.bytes }
        HStack(spacing: 8) {
            if selected.isEmpty {
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            } else {
                Text("已选 \(selected.count) 项 · \(Format.bytes(total))")
                    .font(.callout.weight(.semibold).monospacedDigit())
                ForEach(selected.prefix(3)) { row in
                    HStack(spacing: 2) {
                        Text(Self.chipName(row.name)).lineLimit(1)
                        Button {
                            model.diskSelection.remove(row.path)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 12))
                    .padding(.leading, 8)
                    .padding(.trailing, 4)
                    .padding(.vertical, 2)
                    .background(.background, in: Capsule())
                    .overlay(Capsule().stroke(.quaternary))
                    .fixedSize()
                }
                if selected.count > 3 {
                    Text("还有 \(selected.count - 3) 项").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Button("AI 分析") { selected.forEach { model.analyze(path: $0.path) } }
                    .controlSize(.small)
                Button("复制路径") { model.copy(selected.map(\.path).joined(separator: "\n")) }
                    .controlSize(.small)
                Button("清理所选…") { openPlan(wholePlan(selected)) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("清空") { model.diskSelection.removeAll() }
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(Color.cardSurface)
        .overlay(alignment: .top) { Divider() }
    }

    /// 没选中时显示当前列表的条数和合计；有筛选时同时显示筛掉了多少。
    private var summary: String {
        let bytes = rows.reduce(0) { $0 + $1.bytes }
        if model.diskFilter.isActive {
            return "显示 \(rows.count) / \(listing.rows.count) 项 · \(Format.bytes(bytes))"
        }
        return "共 \(listing.rows.count) 项 · \(Format.bytes(bytes))"
    }

    private func wholePlan(_ rows: [DiskRow]) -> CleanupPlan {
        CleanupPlan(title: "磁盘手动清理", items: rows.map { row in
            PlanItem(
                id: "path:" + row.path, title: row.name, ruleID: model.customRule(for: row.path)?.id,
                action: .removePath(row.path), estimatedBytes: row.bytes, risk: .review,
                reason: "在磁盘页手动选择", alwaysDelete: false
            )
        })
    }
}

private struct GitStatusTag: View {
    var status: GitEntryStatus

    var body: some View {
        switch status.state {
        case .modified:
            Tag(text: status.count > 0 ? "有修改 \(status.count)" : "有修改", tint: .orange)
        case .untracked:
            Tag(text: "未跟踪", tint: .blue)
        case .ignored:
            Tag(text: "已忽略", tint: .green)
        case .repoData:
            Tag(text: "仓库数据", tint: .secondary)
        }
    }
}

/// 因为还没有完全磁盘访问权限而被跳过的目录：点一下去设置页的权限区。
private struct PermissionSkipTag: View {
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text("未授权跳过")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .foregroundStyle(.secondary)
                .background(Color.secondary.opacity(0.14), in: Capsule())
                .overlay(Capsule().stroke(hovered ? Color.accentColor : Color.clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help("这次扫描没有完全磁盘访问权限，跳过了它")
    }
}
