import MSMCore
import SwiftUI

private extension View {
    func gitCard(highlight: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: SpatialMetrics.cardRadius, style: .continuous)
        return clipShape(shape)
            .background(WorkspaceStyle.accent.opacity(highlight ? 0.08 : 0), in: shape)
            .glassSurface(cornerRadius: SpatialMetrics.cardRadius, material: .regularMaterial)
            .overlay(shape.strokeBorder(highlight ? WorkspaceStyle.accent.opacity(0.55) : Color.clear, lineWidth: 1))
    }
}

/// Git 资产：按远端分组。卡片默认收起，展开后才排版里面的工作区行。
struct GitView: View {
    @Environment(AppModel.self) private var model
    @State private var operation: GitOperation?
    @State private var returnGroup: String?
    @State private var query = ""
    @State private var filter: GitFilter = .all
    @State private var sortKey: GitSortKey = .total
    @State private var descending = true
    @State private var open = Set<String>()
    @State private var showMissing = Set<String>()

    private enum GitFilter: String, CaseIterable, Identifiable {
        case all, dirty, unpushed, suggest, multi

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: "全部"
            case .dirty: "有修改"
            case .unpushed: "有未推送"
            case .suggest: "建议处理"
            case .multi: "多份克隆"
            }
        }

        func matches(_ item: RepoGroup) -> Bool {
            switch self {
            case .all: true
            case .dirty: item.stats.dirty + item.stats.untracked > 0
            case .unpushed: item.stats.unpushed > 0
            case .suggest: item.stats.missing > 0 || item.stats.idle > 0
            case .multi: item.group.clones.count > 1
            }
        }
    }

    private enum GitSortKey: String, CaseIterable, Identifiable {
        case total, git, wt, count, last, name

        var id: String { rawValue }

        var title: String {
            switch self {
            case .total: "总占用"
            case .git: ".git 大小"
            case .wt: "工作区文件"
            case .count: "工作区数"
            case .last: "最近活动"
            case .name: "名称"
            }
        }
    }

    private struct RepoStats {
        var git: Int64 = 0
        var worktree: Int64 = 0
        var total: Int64 { git + worktree }
        var worktrees: [GitWorktree] = []
        var live = 0
        var missing = 0
        var dirty = 0
        var untracked = 0
        var unpushed = 0
        var unknown = false
        var idle = 0
        var last: Int64 = 0
    }

    private struct RepoGroup: Identifiable {
        var group: GitRemoteGroup
        var stats: RepoStats
        var name: String
        var id: String { group.key }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let operation {
                GitPreview(operation: operation) {
                    returnGroup = model.inventory?.groups.first { group in
                        group.clones.contains { $0.commonDir == operation.commonDir }
                    }?.key
                    self.operation = nil
                }
                .id(operation)
            } else {
                header
                if let inventory = model.inventory {
                    let groups = makeGroups(inventory)
                    tiles(groups)
                    toolbar(groups)
                    repoList(groups)
                } else if model.isRefreshingGit {
                    ProgressView(model.gitProgress ?? "正在盘点 Git 仓库…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    EmptyState(
                        symbol: "arrow.triangle.branch",
                        title: "还没有盘点",
                        message: "从已扫描的目录查找仓库，按远端地址合并显示多份克隆。",
                        action: model.roots.isEmpty ? ("先扫描整个磁盘", { model.scan() }) : ("开始盘点", { model.refreshGit() })
                    )
                }
            }
        }
        .background(.clear)
        .tint(WorkspaceStyle.accent)
        .onChange(of: sortKey) { _, key in
            descending = key != .name
        }
    }

    // MARK: - 头部与数字块

    private var header: some View {
        WorkspaceHeader(.git) {
            if model.isRefreshingGit {
                ProgressView().controlSize(.small)
                Text(model.gitProgress ?? "正在盘点…").lineLimit(1).font(.callout)
            } else if let inventory = model.inventory {
                Text("盘点于 \(Format.relative(inventory.generatedAt))").font(.callout).foregroundStyle(.secondary)
            }
            Button("磁盘空间") { model.navigate(page: .disk) }
                .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
            Button(model.inventory == nil ? "盘点" : "重新盘点") { model.refreshGit() }
                .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                .disabled(model.isRefreshingGit || (model.inventory == nil && model.roots.isEmpty))
        }
    }

    private func makeGroups(_ inventory: GitInventory) -> [RepoGroup] {
        inventory.groups.map { group in
            let worktrees = group.clones.flatMap(\.worktrees)
            var stats = RepoStats()
            stats.git = group.gitDirBytes
            stats.worktree = worktrees.reduce(0) { $0 + $1.bytes }
            stats.worktrees = worktrees
            stats.live = worktrees.filter(\.exists).count
            stats.missing = worktrees.filter { !$0.exists }.count
            stats.dirty = worktrees.filter { $0.exists && $0.state == .dirty }.count
            stats.untracked = worktrees.filter { $0.exists && ($0.state == .untrackedOnly || $0.untrackedCount > 0) }.count
            stats.unpushed = group.clones.reduce(0) { $0 + max(0, $1.unpushedCommits ?? 0) }
            stats.unknown = worktrees.contains { $0.state == .unknown } || group.clones.contains { $0.error != nil || $0.unpushedCommits == nil }
            stats.idle = worktrees.filter { idle($0) }.count
            stats.last = worktrees.map(\.lastActivity).max() ?? 0
            return RepoGroup(group: group, stats: stats, name: repoName(group))
        }
    }

    private func tiles(_ groups: [RepoGroup]) -> some View {
        let git = groups.reduce(0) { $0 + $1.stats.git }
        let wt = groups.reduce(0) { $0 + $1.stats.worktree }
        let clones = groups.reduce(0) { $0 + $1.group.clones.count }
        let worktrees = groups.reduce(0) { $0 + $1.stats.worktrees.count }
        let unpushed = groups.filter { $0.stats.unpushed > 0 }.count
        let suggest = groups.filter { $0.stats.missing > 0 || $0.stats.idle > 0 }.count
        let missing = groups.filter { $0.stats.missing > 0 }.count
        let idle = groups.filter { $0.stats.idle > 0 }.count
        let multi = groups.filter { $0.group.clones.count > 1 }.count
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Git 总占用").font(.callout).foregroundStyle(.secondary)
                Text(Format.bytes(git + wt)).font(.title2.bold().monospacedDigit())
                composition(git: git, worktree: wt)
            }
            .frame(minWidth: 205, maxWidth: .infinity, minHeight: 70, alignment: .leading)
            .padding(14)
            .gitCard(highlight: true)
            gitTile("仓库 / 克隆 / 工作区", "\(groups.count) / \(clones) / \(worktrees)", "多份克隆 \(multi)", .multi)
            gitTile("有未推送提交", "\(unpushed)", "按仓库计数", .unpushed)
            gitTile("建议处理", "\(suggest)", "失效 \(missing) · 闲置 \(idle)", .suggest)
                .help("含失效登记或超过 21 天没有活动的干净工作区")
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
    }

    private func gitTile(_ title: String, _ value: String, _ detail: String, _ key: GitFilter) -> some View {
        Button { toggleFilter(key) } label: {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.callout).foregroundStyle(.secondary)
                Text(value).font(.title2.bold().monospacedDigit())
                    .foregroundStyle(key == .unpushed && value != "0" ? Color.orange : Color.primary)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 70, alignment: .leading)
            .padding(14)
            .gitCard(highlight: filter == key)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("筛选\(key.title)，\(title) \(value)，\(detail)")
    }

    private func toolbar(_ groups: [RepoGroup]) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11.5)).foregroundStyle(.secondary)
                TextField("搜索仓库、路径、分支", text: $query).textFieldStyle(.plain).font(.system(size: 12))
            }
            .padding(.horizontal, 11)
            .frame(minWidth: 150, maxWidth: 230, minHeight: 30, maxHeight: 30)
            .background(Color.primary.opacity(0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))

            GlassSegmentedControl(
                selection: $filter,
                items: GitFilter.allCases.map { key in
                    .init(value: key, title: "\(key.title) \(groups.filter(key.matches).count)")
                }
            )
            Spacer(minLength: 0)
            Picker("排序", selection: $sortKey) {
                ForEach(GitSortKey.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden().fixedSize()
            Button { descending.toggle() } label: {
                Image(systemName: descending ? "arrow.down" : "arrow.up")
            }
            .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
            .help(descending ? "降序，切换为升序" : "升序，切换为降序")
            Menu {
                Button("全部展开") { withAnimation(SpatialMetrics.spring) { open = Set(groups.map(\.id)) } }
                Button("全部收起") { withAnimation(SpatialMetrics.spring) { open.removeAll() } }
            } label: {
                Image(systemName: "chevron.up.chevron.down")
            }
            .fixedSize()
            .help("展开或收起全部仓库")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func filters(_ groups: [RepoGroup]) -> some View {
        ForEach(GitFilter.allCases) { key in
            Text("\(key.title) \(groups.filter(key.matches).count)").tag(key)
        }
    }

    private func toggleFilter(_ item: GitFilter) {
        filter = filter == item && item != .all ? .all : item
    }

    // MARK: - 列表

    private func repoList(_ groups: [RepoGroup]) -> some View {
        let list = visibleGroups(groups)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(list) { item in
                        repoCard(item)
                            .id(item.id)
                    }
                    if list.isEmpty {
                        Text("没有匹配的仓库")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(40)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .onAppear {
                if let returnGroup {
                    self.returnGroup = nil
                    proxy.scrollTo(returnGroup, anchor: .top)
                } else {
                    scrollToFocus(proxy)
                }
            }
            .onChange(of: model.gitFocus) { _, _ in scrollToFocus(proxy) }
            .onChange(of: model.inventory?.generatedAt) { _, _ in scrollToFocus(proxy) }
        }
    }

    private func visibleGroups(_ groups: [RepoGroup]) -> [RepoGroup] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = groups.filter(filter.matches)
        if !q.isEmpty {
            result = result.filter { item in
                if item.name.lowercased().contains(q) { return true }
                if item.group.displayURL.lowercased().contains(q) { return true }
                if item.group.clones.contains(where: { $0.commonDir.lowercased().contains(q) }) { return true }
                return item.stats.worktrees.contains { worktree in
                    worktree.path.lowercased().contains(q) || (worktree.branch ?? "").lowercased().contains(q)
                }
            }
        }
        result.sort { lhs, rhs in
            let comparison: ComparisonResult
            switch sortKey {
            case .name:
                comparison = lhs.name.localizedStandardCompare(rhs.name)
            case .total:
                comparison = compare(lhs.stats.total, rhs.stats.total)
            case .git:
                comparison = compare(lhs.stats.git, rhs.stats.git)
            case .wt:
                comparison = compare(lhs.stats.worktree, rhs.stats.worktree)
            case .count:
                comparison = compare(Int64(lhs.stats.worktrees.count), Int64(rhs.stats.worktrees.count))
            case .last:
                comparison = compare(lhs.stats.last, rhs.stats.last)
            }
            if comparison == .orderedSame { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
            return (comparison == .orderedAscending) != descending
        }
        return result
    }

    private func compare(_ lhs: Int64, _ rhs: Int64) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    private func scrollToFocus(_ proxy: ScrollViewProxy) {
        guard let path = model.gitFocus, let inventory = model.inventory else { return }
        guard let group = inventory.groups.first(where: { group in
            group.clones.contains { clone in clone.worktrees.contains { $0.path == path } }
        }) else { return }
        if filter != .all || !query.isEmpty {
            filter = .all
            query = ""
        }
        for clone in group.clones where clone.worktrees.contains(where: { $0.path == path && !$0.exists }) {
            showMissing.insert(clone.commonDir)
        }
        open.insert(group.key)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            withAnimation { proxy.scrollTo(group.key, anchor: .center) }
        }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if model.gitFocus == path { model.gitFocus = nil }
        }
    }

    // MARK: - 卡片

    private func repoCard(_ item: RepoGroup) -> some View {
        let isOpen = open.contains(item.id)
        return VStack(spacing: 0) {
            repoHeader(item, isOpen: isOpen)
            if isOpen {
                VStack(spacing: 0) {
                    ForEach(Array(item.group.clones.enumerated()), id: \.element.id) { index, clone in
                        if item.group.clones.count > 1 {
                            cloneHeader(clone, index: index)
                        }
                        cloneRows(clone)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(SpatialMetrics.spring, value: isOpen)
        .gitCard(highlight: isFocused(item))
    }

    private func repoHeader(_ item: RepoGroup, isOpen: Bool) -> some View {
        let stats = item.stats
        return Button {
            withAnimation(SpatialMetrics.spring) {
                if isOpen { open.remove(item.id) } else { open.insert(item.id) }
            }
            model.gitFocus = nil
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.caption.bold()).foregroundStyle(.secondary).frame(width: 12)
                VStack(alignment: .leading, spacing: 4) {
                    Label(item.name, systemImage: "arrow.triangle.branch")
                        .font(.body.weight(.semibold))
                    Text(repoSub(item.group)).font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(item.group.displayURL)
                composition(git: stats.git, worktree: stats.worktree)
                    .frame(width: 193)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(Format.bytes(stats.total)).font(.body.bold().monospacedDigit())
                    Text(Format.relative(epoch: stats.last)).font(.caption).foregroundStyle(.secondary)
                }
                .frame(width: 82, alignment: .trailing)
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(item.group.clones.count) 份克隆 · \(stats.live) 个工作区")
                        .foregroundStyle(.secondary)
                    Text(statusSummary(stats))
                        .foregroundStyle(stats.unpushed > 0 || stats.dirty > 0 || stats.unknown ? Color.orange : WorkspaceStyle.accent)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
                .frame(width: 184, alignment: .leading)
            }
            .padding(14)
            .background(isOpen ? WorkspaceStyle.accent.opacity(0.06) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpen ? "已展开" : "已收起")
    }

    private func statusSummary(_ stats: RepoStats) -> String {
        var parts: [String] = []
        if stats.unpushed > 0 { parts.append("\(stats.unpushed) 个提交未推送") }
        if stats.dirty > 0 { parts.append("\(stats.dirty) 个有修改") }
        if stats.untracked > 0 { parts.append("\(stats.untracked) 个有未跟踪") }
        if stats.missing > 0 { parts.append("\(stats.missing) 个失效") }
        if stats.idle > 0 { parts.append("\(stats.idle) 个闲置") }
        if stats.unknown || stats.worktrees.isEmpty { parts.append("状态未知") }
        return parts.isEmpty ? "工作区干净" : parts.joined(separator: " · ")
    }

    private func composition(git: Int64, worktree: Int64) -> some View {
        let ratio = git + worktree > 0 ? Double(git) / Double(git + worktree) : 0
        return VStack(alignment: .leading, spacing: 5) {
            GeometryReader { proxy in
                Capsule()
                    .fill(worktree > 0 ? Color.blue : .secondary.opacity(0.12))
                    .overlay(alignment: .leading) {
                        Rectangle().fill(WorkspaceStyle.accent).frame(width: proxy.size.width * ratio)
                    }
                    .clipShape(Capsule())
            }
            .frame(height: 6)
            HStack(spacing: 4) {
                Circle().fill(WorkspaceStyle.accent).frame(width: 6, height: 6)
                Text(".git \(Format.bytes(git))")
                Circle().fill(Color.blue).frame(width: 6, height: 6).padding(.leading, 4)
                Text("工作区 \(Format.bytes(worktree))")
            }
            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
        }
        .help(".git \(Format.bytes(git))（共享提交历史）+ 工作区文件 \(Format.bytes(worktree))（不含 .git）")
    }

    private func isFocused(_ item: RepoGroup) -> Bool {
        guard let path = model.gitFocus else { return false }
        return item.stats.worktrees.contains { $0.path == path }
    }

    // MARK: - 展开内容

    private func cloneHeader(_ clone: GitClone, index: Int) -> some View {
        HStack(spacing: 8) {
            Text("克隆 \(index + 1)").font(.caption.weight(.semibold))
            Text(PathUtil.display(clone.mainWorktree ?? clone.commonDir))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("· 合计 \(Format.bytes(clone.gitDirBytes + clone.worktrees.reduce(0) { $0 + $1.bytes }))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.leading, 42)
        .padding(.trailing, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.035))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func cloneRows(_ clone: GitClone) -> some View {
        let live = clone.worktrees.filter(\.exists).sorted { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            return lhs.bytes > rhs.bytes
        }
        let dead = clone.worktrees.filter { !$0.exists }
        let expandedMissing = showMissing.contains(clone.commonDir)
        return VStack(spacing: 0) {
            gitRow(clone)
            ForEach(live) { worktree in
                worktreeRow(clone: clone, worktree: worktree, main: clone.main)
            }
            if !dead.isEmpty {
                missingRow(clone: clone, dead: dead, expanded: expandedMissing)
                if expandedMissing {
                    ForEach(dead) { worktree in
                        worktreeRow(clone: clone, worktree: worktree, main: clone.main)
                    }
                }
            }
        }
        .controlSize(.small)
    }

    private func gitRow(_ clone: GitClone) -> some View {
        HStack(spacing: 10) {
            Button(".git") { model.reveal(inDisk: clone.commonDir) }
                .buttonStyle(.link).frame(width: 64, alignment: .leading)
                .help("在磁盘中查看仓库数据")
            VStack(alignment: .leading, spacing: 4) {
                Text(PathUtil.display(clone.commonDir))
                    .lineLimit(1).truncationMode(.middle).help(clone.commonDir)
                HStack(spacing: 6) {
                    unpushedTag(clone)
                    Text(branchSummary(clone)).foregroundStyle(.secondary)
                }
                if let error = clone.error { Text(error).foregroundStyle(.orange) }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(Format.bytes(clone.gitDirBytes)).font(.callout.weight(.semibold).monospacedDigit())
            HStack {
                if let worktree = clone.mainWorktree {
                    Button("瘦身…") { operation = .slimClone(commonDir: clone.commonDir, worktree: worktree) }
                    Button("删除仓库…") { operation = .deleteClone(commonDir: clone.commonDir, worktree: worktree) }
                }
            }
            .frame(width: 155, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(WorkspaceStyle.accent.opacity(0.04))
    }

    private func branchSummary(_ clone: GitClone) -> String {
        var parts: [String] = []
        parts.append("\(clone.worktrees.count) 个工作区共用")
        if clone.packBytes > 0 { parts.append("pack \(Format.bytes(clone.packBytes))") }
        if clone.shallow { parts.append("浅克隆") }
        if clone.localBranches > 0 { parts.append("\(clone.localBranches) 个本地分支") }
        if clone.stashCount > 0 { parts.append("\(clone.stashCount) 个 stash") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func unpushedTag(_ clone: GitClone) -> some View {
        if clone.unpushedCommits == nil {
            Tag(text: "未推送：未知")
        } else if let count = clone.unpushedCommits, count > 0 {
            Tag(text: "\(count) 个未推送", tint: .orange)
        } else if clone.remoteURL == nil {
            Tag(text: "无远端")
        } else {
            Tag(text: "已全部推送", tint: WorkspaceStyle.accent)
        }
    }

    private func worktreeRow(clone: GitClone, worktree: GitWorktree, main: GitWorktree?) -> some View {
        HStack(spacing: 10) {
            Text(worktree.isMain ? "主工作区" : "worktree")
                .foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(worktreePath(worktree, main: main))
                    .lineLimit(1).truncationMode(.middle).help(worktree.path)
                HStack(spacing: 5) {
                    Text(worktree.branch ?? (worktree.detached ? "detached" : "—"))
                        .foregroundStyle(WorkspaceStyle.accent)
                        .lineLimit(1).truncationMode(.middle).help(worktree.branch ?? "")
                    worktreeStateTag(worktree)
                    if idle(worktree) { Tag(text: "21 天没动") }
                    if worktree.locked { Tag(text: "已锁定") }
                }
                if let error = worktree.statusError { Text(error).foregroundStyle(.orange) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 4) {
                Text(worktree.exists ? Format.bytes(worktree.bytes) : "—").bold().monospacedDigit()
                if worktree.exists {
                    Text(Format.relative(epoch: worktree.lastActivity)).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack {
                if worktree.exists {
                    Button("在磁盘中查看") { model.reveal(inDisk: worktree.path) }
                    if !worktree.isMain {
                        Button("移除…") {
                            operation = .removeWorktree(commonDir: clone.commonDir, worktree: worktree.path)
                        }
                    }
                }
            }
            .frame(width: 155, alignment: .trailing)
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(model.gitFocus == worktree.path ? WorkspaceStyle.accent.opacity(0.1) : .clear)
        .overlay(alignment: .top) { Divider() }
    }

    private func worktreePath(_ worktree: GitWorktree, main: GitWorktree?) -> String {
        if !worktree.isMain, let main, PathUtil.isAncestor(main.path, of: worktree.path) {
            return "./" + worktree.path.dropFirst(main.path.count + 1)
        }
        return PathUtil.display(worktree.path)
    }

    @ViewBuilder
    private func worktreeStateTag(_ worktree: GitWorktree) -> some View {
        switch worktree.state {
        case .clean: Tag(text: "干净", tint: WorkspaceStyle.accent)
        case .dirty:
            Tag(text: "\(worktree.modifiedCount) 处修改", tint: .orange)
            if worktree.untrackedCount > 0 {
                Tag(text: "\(worktree.untrackedCount) 个未跟踪", tint: .blue)
            }
        case .untrackedOnly: Tag(text: "\(worktree.untrackedCount) 个未跟踪", tint: .blue)
        case .unknown: Tag(text: "状态未知")
        case .missing: Tag(text: "已失效")
        }
    }

    private func missingRow(clone: GitClone, dead: [GitWorktree], expanded: Bool) -> some View {
        HStack(spacing: 8) {
            Text("失效登记")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 58, alignment: .leading)
            HStack(spacing: 4) {
                Text("\(dead.count) 个 worktree 的目录已不存在，只剩登记信息")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(expanded ? "收起" : "展开") {
                    if expanded { showMissing.remove(clone.commonDir) } else { showMissing.insert(clone.commonDir) }
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(WorkspaceStyle.accent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(Format.bytes(dead.reduce(0) { $0 + $1.adminBytes }))
                .font(.caption.monospacedDigit())
            HStack {
                Button("清理登记…") {
                    operation = .pruneWorktrees(commonDir: clone.commonDir)
                }
                .controlSize(.small)
            }
            .frame(width: 155, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.025))
    }

    // MARK: - 文本

    private func repoName(_ group: GitRemoteGroup) -> String {
        var value = group.displayURL
        if value.hasSuffix(".git") { value.removeLast(4) }
        let separator: Character = value.contains("/") ? "/" : ":"
        return String(value.split(separator: separator).last ?? Substring(value))
    }

    private func repoSub(_ group: GitRemoteGroup) -> String {
        if group.key.hasPrefix("local:") { return "无远端" }
        var value = group.displayURL
        if value.hasPrefix("git@") { value = String(value.dropFirst(4)) }
        if value.hasSuffix(".git") { value.removeLast(4) }
        return value
    }

    private func idle(_ worktree: GitWorktree) -> Bool {
        guard !worktree.isMain, worktree.exists, worktree.state == .clean, worktree.lastActivity > 0 else { return false }
        return Int64(Date().timeIntervalSince1970) - worktree.lastActivity > 21 * 86_400
    }
}

private struct GitPreview: View {
    @Environment(AppModel.self) private var model
    var operation: GitOperation
    var cancel: () -> Void
    @State private var failed = false
    @State private var preview: GitActionPreview?
    @State private var mode: DeletionMode = .trash

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(action: cancel) { Label("返回仓库", systemImage: "chevron.left") }
                Text(operation.title).font(.title2.weight(.semibold))
            }
            Text(PathUtil.display(operation.path))
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let preview {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        Text("预计回收 \(Format.bytes(preview.estimatedBytes))").font(.headline)
                        ForEach(preview.blockers, id: \.self) { Label($0, systemImage: "xmark.octagon.fill").foregroundStyle(.red) }
                        ForEach(preview.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        SectionTitle(text: "步骤")
                        ForEach(Array(preview.steps.enumerated()), id: \.offset) { index, step in
                            Text("\(index + 1). \(step)").font(.callout)
                        }
                        if !preview.backup.isEmpty {
                            SectionTitle(text: "未跟踪 / 被忽略的内容", detail: "备份 \(Format.bytes(preview.backupBytes))")
                            ForEach(preview.backup, id: \.path) { entry in
                                HStack {
                                    Tag(text: entry.included ? "备份" : "丢弃", tint: entry.included ? WorkspaceStyle.accent : .secondary)
                                    Text(entry.path).font(.caption.monospaced()).textSelection(.enabled)
                                    Spacer()
                                    Text(entry.reason).font(.caption).foregroundStyle(.secondary)
                                    Text(Format.bytes(entry.bytes)).font(.caption.monospacedDigit()).frame(width: 70, alignment: .trailing)
                                }
                            }
                        }
                    }
                    .padding(18)
                    .gitCard()
                }
                if case .pruneWorktrees = operation {} else {
                    GlassSegmentedControl(
                        selection: $mode,
                        items: DeletionMode.allCases.map { .init(value: $0, title: $0.title) }
                    )
                    if mode == .delete {
                        Label("直接删除后无法从废纸篓恢复。", systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                    }
                }
            } else if failed {
                Text("无法读取仓库状态，请返回后重新盘点。").foregroundStyle(.orange)
                Spacer()
            } else {
                HStack { ProgressView().controlSize(.small); Text("正在读取仓库最新状态…").foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button("取消") { cancel() }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                    .keyboardShortcut(.cancelAction)
                Button(preview?.canExecute == false ? "无法执行" : "确认执行") {
                    guard let preview, preview.canExecute, preview.operation == operation else { return }
                    model.execute(CleanupPlan(title: preview.title, items: [PlanItem(
                        id: "git:" + operation.kind + ":" + operation.path, title: preview.title + " " + PathUtil.display(operation.path), ruleID: nil,
                        action: .git(operation), estimatedBytes: preview.estimatedBytes, risk: .review,
                        reason: preview.steps.joined(separator: "；"), alwaysDelete: false
                    )]), mode: mode)
                    cancel()
                }
                .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
                .disabled(!(preview?.canExecute ?? false))
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            mode = model.deletionMode()
            let result = await model.gitPreview(operation)
            guard !Task.isCancelled else { return }
            preview = result
            failed = result == nil
        }
    }
}
