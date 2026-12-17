import MSMCore
import SwiftUI

/// Git 资产：按远端分组。卡片默认收起，展开后才排版里面的工作区行。
struct GitView: View {
    @Environment(AppModel.self) private var model
    @State private var operation: GitOperation?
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
            header
            if let inventory = model.inventory {
                let groups = makeGroups(inventory)
                tiles(groups)
                toolbar(groups)
                Divider()
                repoList(groups)
            } else if model.isRefreshingGit {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(model.gitProgress ?? "正在盘点 Git 仓库…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyState(
                    symbol: "arrow.triangle.branch",
                    title: "还没有盘点",
                    message: "",
                    action: model.roots.isEmpty ? ("先扫描整个磁盘", { model.scan() }) : ("开始盘点", { model.refreshGit() })
                )
            }
        }
        .sheet(item: $operation) { operation in
            GitPreviewSheet(operation: operation)
        }
        .onChange(of: sortKey) { _, key in
            descending = key != .name
        }
    }

    // MARK: - 头部与数字块

    private var header: some View {
        HStack(spacing: 10) {
            Text("Git 仓库").font(.title2.weight(.semibold))
            if let inventory = model.inventory {
                Text("盘点于 \(Format.relative(inventory.generatedAt))")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            if model.isRefreshingGit {
                ProgressView().controlSize(.small)
                Text(model.gitProgress ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button(model.inventory == nil ? "盘点" : "重新盘点") { model.refreshGit() }
                .disabled(model.isRefreshingGit)
        }
        .padding(.horizontal, 20)
        .padding(.top, 16)
        .padding(.bottom, 10)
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
            stats.untracked = worktrees.filter { $0.exists && $0.state == .untrackedOnly }.count
            stats.unpushed = group.clones.reduce(0) { $0 + (($1.unpushedCommits ?? 0) > 0 ? $1.unpushedCommits ?? 0 : 0) }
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
            gitTile(title: "git 相关总占用", value: Format.bytes(git + wt)) {
                HStack(spacing: 4) {
                    Rectangle().fill(Color.purple).frame(width: 7, height: 7)
                    Text(".git \(Format.bytes(git))")
                    Text("·").foregroundStyle(.tertiary)
                    Rectangle().fill(Color.accentColor).frame(width: 7, height: 7)
                    Text("工作区文件 \(Format.bytes(wt))")
                }
            }
            gitTile(title: "仓库 / 克隆 / 工作区", value: "\(groups.count) / \(clones) / \(worktrees)") {
                Text("同一远端有多份克隆的 \(multi) 个")
            }
            gitTile(title: "有未推送提交", value: "\(unpushed)", tint: .orange, action: { toggleFilter(.unpushed) }) {
                Text("个仓库")
            }
            gitTile(title: "建议处理", value: "\(suggest)", action: { toggleFilter(.suggest) }) {
                Text("失效登记 \(missing) · 21 天没动的 worktree \(idle)")
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func gitTile<Detail: View>(
        title: String, value: String, tint: Color = .primary,
        action: (() -> Void)? = nil, @ViewBuilder detail: () -> Detail
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.bold).monospacedDigit()).foregroundStyle(tint)
            detail()
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { action?() }
    }

    // MARK: - 工具行

    private func toolbar(_ groups: [RepoGroup]) -> some View {
        HStack(spacing: 10) {
            TextField("搜索仓库、路径、分支", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 120, maxWidth: 190)

            HStack(spacing: 1) {
                ForEach(GitFilter.allCases) { item in
                    Button { toggleFilter(item) } label: {
                        HStack(spacing: 3) {
                            Text(item.title)
                            Text("\(groups.filter(item.matches).count)")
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

            Spacer(minLength: 6)

            Text("排序").font(.caption).foregroundStyle(.secondary)
            Picker("排序", selection: $sortKey) {
                ForEach(GitSortKey.allCases) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()

            Button(descending ? "降序 ▼" : "升序 ▲") { descending.toggle() }
                .controlSize(.small)
                .help("切换升序 / 降序")

            Button("全部展开") { open = Set(groups.map(\.id)) }
                .controlSize(.small)
            Button("全部收起") { open.removeAll() }
                .controlSize(.small)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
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
            .onAppear { scrollToFocus(proxy) }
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
        if !filter.matches(RepoGroup(group: group, stats: RepoStats(), name: repoName(group))) || !query.isEmpty {
            filter = .all
            query = ""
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
                        cloneRows(item: item, clone: clone)
                    }
                }
            }
        }
        .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isFocused(item) ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isFocused(item) ? 2 : 1)
        )
    }

    private func repoHeader(_ item: RepoGroup, isOpen: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            HStack(spacing: 7) {
                Text(item.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(repoSub(item.group)).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            composition(item.stats)
                .frame(width: 200)

            Text(Format.bytes(item.stats.total))
                .font(.body.weight(.bold).monospacedDigit())
                .frame(width: 84, alignment: .trailing)

            HStack(spacing: 3) {
                Text("\(item.stats.live) 个工作区").font(.caption).foregroundStyle(.secondary)
                if item.stats.missing > 0 {
                    Text("+\(item.stats.missing) 失效").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .frame(width: 130, alignment: .leading)

            HStack(spacing: 4) {
                statusChips(item.stats, cloneCount: item.group.clones.count)
            }
            .frame(width: 220, alignment: .leading)
            .clipped()

            Text(Format.relative(epoch: item.stats.last))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(isOpen ? Color.primary.opacity(0.08) : Color.primary.opacity(0.04))
        .contentShape(Rectangle())
        .onTapGesture {
            if isOpen { open.remove(item.id) } else { open.insert(item.id) }
            model.gitFocus = nil
        }
    }

    @ViewBuilder
    private func statusChips(_ stats: RepoStats, cloneCount: Int) -> some View {
        if cloneCount > 1 { Tag(text: "\(cloneCount) 份克隆", tint: .purple) }
        if stats.missing > 0 { Tag(text: "\(stats.missing) 个已失效") }
        if stats.dirty > 0 { Tag(text: "\(stats.dirty) 个有修改", tint: .orange) }
        if stats.untracked > 0 { Tag(text: "\(stats.untracked) 个有未跟踪", tint: .blue) }
        if stats.unpushed > 0 { Tag(text: "\(stats.unpushed) 个未推送", tint: .orange) }
        if stats.idle > 0 { Tag(text: "\(stats.idle) 个 21 天没动") }
        if cloneCount <= 1, stats.missing == 0, stats.dirty == 0, stats.untracked == 0, stats.unpushed == 0, stats.idle == 0 {
            Tag(text: "干净", tint: .green)
        }
    }

    private func composition(_ stats: RepoStats) -> some View {
        let ratio = stats.total > 0 ? Double(stats.git) / Double(stats.total) : 0
        return VStack(alignment: .leading, spacing: 3) {
            GeometryReader { proxy in
                HStack(spacing: 1) {
                    if stats.git > 0 {
                        Rectangle().fill(Color.purple).frame(width: Swift.max(2, proxy.size.width * ratio))
                    }
                    Rectangle().fill(Color.accentColor)
                }
                .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            .frame(height: 8)
            HStack(spacing: 4) {
                Rectangle().fill(Color.purple).frame(width: 7, height: 7)
                Text(".git \(Format.bytes(stats.git))").font(.caption2).foregroundStyle(.secondary)
                Rectangle().fill(Color.accentColor).frame(width: 7, height: 7).padding(.leading, 4)
                Text("工作区 \(Format.bytes(stats.worktree))").font(.caption2).foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
        .help(".git \(Format.bytes(stats.git))（提交历史，所有工作区共用）+ 工作区文件 \(Format.bytes(stats.worktree))（\(stats.live) 个工作区，不含 .git）")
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

    private func cloneRows(item: RepoGroup, clone: GitClone) -> some View {
        let live = clone.worktrees.filter(\.exists).sorted { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain }
            return lhs.bytes > rhs.bytes
        }
        let dead = clone.worktrees.filter { !$0.exists }
        let expandedMissing = showMissing.contains(clone.commonDir)
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("工作区")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 66)
                Text("分支").frame(width: 150, alignment: .leading)
                Text("状态").frame(width: 190, alignment: .leading)
                Text("大小").frame(width: 90, alignment: .trailing)
                Text("最近活动").frame(width: 90, alignment: .trailing)
                Text("").frame(width: 190)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.025))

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
            Divider()
        }
    }

    private func gitRow(_ clone: GitClone) -> some View {
        HStack(spacing: 8) {
            Text(".git")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.purple)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 58, alignment: .leading)
            HStack(spacing: 5) {
                Text(PathUtil.display(clone.commonDir))
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("提交历史，\(clone.worktrees.count) 个工作区共用\(clone.packBytes > 0 ? " · pack \(Format.bytes(clone.packBytes))" : "")\(clone.shallow ? " · 浅克隆" : "")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(branchSummary(clone))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 150, alignment: .leading)
                .lineLimit(1)
            unpushedTag(clone)
                .frame(width: 190, alignment: .leading)
            Text(Format.bytes(clone.gitDirBytes))
                .font(.callout.weight(.semibold).monospacedDigit())
                .frame(width: 90, alignment: .trailing)
            Text("")
                .frame(width: 90)
            HStack(spacing: 6) {
                if clone.mainWorktree != nil {
                    Button("瘦身…") {
                        operation = .slimClone(commonDir: clone.commonDir, worktree: clone.mainWorktree ?? clone.commonDir)
                    }
                    .controlSize(.small)
                    Button("删除仓库…") {
                        operation = .deleteClone(commonDir: clone.commonDir, worktree: clone.mainWorktree ?? clone.commonDir)
                    }
                    .controlSize(.small)
                }
            }
            .frame(width: 190, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.purple.opacity(0.07))
    }

    private func branchSummary(_ clone: GitClone) -> String {
        var parts: [String] = []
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
            Tag(text: "已全部推送", tint: .green)
        }
    }

    private func worktreeRow(clone: GitClone, worktree: GitWorktree, main: GitWorktree?) -> some View {
        HStack(spacing: 8) {
            Text(worktree.isMain ? "主工作区" : "worktree")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(width: 58, alignment: .leading)
            Text(worktreePath(worktree, main: main))
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(worktree.path)
            Text(worktree.branch ?? (worktree.detached ? "detached" : "—"))
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 150, alignment: .leading)
                .help(worktree.branch ?? "")
            HStack(spacing: 4) {
                worktreeStateTag(worktree)
                if idle(worktree) { Tag(text: "21 天没动") }
                if worktree.locked { Tag(text: "已锁定") }
            }
            .frame(width: 190, alignment: .leading)
            Text(worktree.exists ? Format.bytes(worktree.bytes) : "—")
                .font(worktree.exists ? .callout.weight(.semibold).monospacedDigit() : .callout.monospacedDigit())
                .foregroundStyle(worktree.exists ? .primary : .tertiary)
                .frame(width: 90, alignment: .trailing)
            Text(worktree.exists ? Format.relative(epoch: worktree.lastActivity) : "")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 90, alignment: .trailing)
            HStack(spacing: 6) {
                if worktree.exists {
                    Button("在磁盘中查看") { model.reveal(inDisk: worktree.path) }
                        .controlSize(.small)
                    if !worktree.isMain {
                        Button("移除…") {
                            operation = .removeWorktree(commonDir: clone.commonDir, worktree: worktree.path)
                        }
                        .controlSize(.small)
                    }
                }
            }
            .frame(width: 190, alignment: .trailing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .overlay(alignment: .bottom) { Divider().opacity(0.5) }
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
        case .clean: Tag(text: "干净", tint: .green)
        case .dirty: Tag(text: "\(worktree.modifiedCount) 处修改", tint: .orange)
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
                .foregroundStyle(.tint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text("")
                .frame(width: 150)
            Text("")
                .frame(width: 190)
            Text(Format.bytes(dead.reduce(0) { $0 + $1.adminBytes }))
                .font(.caption.monospacedDigit())
                .frame(width: 90, alignment: .trailing)
            Text("")
                .frame(width: 90)
            HStack {
                Button("清理登记…") {
                    operation = .pruneWorktrees(commonDir: clone.commonDir)
                }
                .controlSize(.small)
            }
            .frame(width: 190, alignment: .trailing)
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

extension GitOperation: Identifiable {
    public var id: String { kind + ":" + path }
}

struct GitPreviewSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    var operation: GitOperation
    @State private var preview: GitActionPreview?
    @State private var mode: DeletionMode = .trash

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(operation.title).font(.title3.weight(.semibold))
            Text(PathUtil.display(operation.path))
                .font(.callout.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let preview {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("预计回收 \(Format.bytes(preview.estimatedBytes))").font(.headline)
                        ForEach(preview.blockers, id: \.self) { Label($0, systemImage: "xmark.octagon.fill").foregroundStyle(.red) }
                        ForEach(preview.warnings, id: \.self) { Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        SectionTitle(text: "步骤")
                        ForEach(Array(preview.steps.enumerated()), id: \.offset) { index, step in
                            Text("\(index + 1). \(step)").font(.callout)
                        }
                        if !preview.backup.isEmpty {
                            SectionTitle(text: "未跟踪 / 被忽略的内容", detail: "备份 \(Format.bytes(preview.backupBytes))")
                            ForEach(preview.backup.prefix(40), id: \.path) { entry in
                                HStack {
                                    Tag(text: entry.included ? "备份" : "丢弃", tint: entry.included ? .green : .secondary)
                                    Text(entry.path).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text(entry.reason).font(.caption).foregroundStyle(.secondary)
                                    Text(Format.bytes(entry.bytes)).font(.caption.monospacedDigit()).frame(width: 70, alignment: .trailing)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if case .pruneWorktrees = operation {} else {
                    Picker("删除方式", selection: $mode) {
                        ForEach(DeletionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 280)
                }
            } else {
                HStack { ProgressView().controlSize(.small); Text("正在读取仓库最新状态…").foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("执行") {
                    guard let preview else { return }
                    model.execute(CleanupPlan(title: preview.title, items: [PlanItem(
                        id: "git:" + operation.id, title: preview.title + " " + PathUtil.display(operation.path), ruleID: nil,
                        action: .git(operation), estimatedBytes: preview.estimatedBytes, risk: .review,
                        reason: preview.steps.joined(separator: "；"), alwaysDelete: false
                    )]), mode: mode)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!(preview?.canExecute ?? false))
            }
        }
        .padding(22)
        .frame(width: 720, height: 560)
        .task {
            mode = model.deletionMode()
            preview = await model.gitPreview(operation)
        }
    }
}
