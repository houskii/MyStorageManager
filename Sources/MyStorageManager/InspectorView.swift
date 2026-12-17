import MSMCore
import SwiftUI

/// 磁盘页右侧检查器：结论优先。多选只列最大的几项；单选按 AI → 仓库 → .git → 规则 → 无结论展开。
struct InspectorView: View {
    @Environment(AppModel.self) private var model
    var listing: DiskListing

    @State private var expanded = false
    @State private var pendingPlan: CleanupPlan?

    private var selectedRows: [DiskRow] {
        listing.rows.filter { model.diskSelection.contains($0.path) }
    }

    private var focusRow: DiskRow? {
        selectedRows.count == 1 ? selectedRows[0] : nil
    }

    private var focusPath: String { focusRow?.path ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if selectedRows.count > 1 {
                        multiSelection
                    } else if let row = focusRow {
                        single(row)
                    } else {
                        Text("未选中")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let row = focusRow {
                Divider()
                HStack(spacing: 6) {
                    Button("在 Finder 中显示") { model.reveal(row.path) }
                        .controlSize(.small)
                    Button("复制路径") { model.copy(row.path) }
                        .controlSize(.small)
                    Spacer()
                }
                .padding(12)
            }
        }
        .background(.background)
        .task(id: focusPath) {
            if let row = focusRow, let repo = model.repository(containing: row.path), repo.worktree.path != row.path {
                model.loadGitStatuses(for: listing.path)
                model.loadIgnoreSource(for: row.path, repoRoot: repo.worktree.path)
            }
        }
        .sheet(item: Binding(get: { pendingPlan.map(PlanBox.init) }, set: { pendingPlan = $0?.plan })) { box in
            PlanConfirmSheet(plan: box.plan)
        }
    }

    // MARK: - 多选

    private var multiSelection: some View {
        let rows = selectedRows.sorted { $0.bytes > $1.bytes }
        let total = rows.reduce(0) { $0 + $1.bytes }
        let aiDone = rows.filter { model.aiResults[$0.path] != nil }.count
        let allCustom = rows.allSatisfy { model.isCustom($0.path) }
        return VStack(alignment: .leading, spacing: 10) {
            Text("已选 \(rows.count) 项")
                .font(.title3.weight(.bold))
            Text("\(Format.bytes(total)) · \(aiDone) 项有 AI 结论")
                .font(.callout)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            InspectorCard(title: "最大的几项") {
                VStack(spacing: 3) {
                    ForEach(rows.prefix(5)) { row in
                        HStack(spacing: 8) {
                            Text(row.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(Format.bytes(row.bytes)).monospacedDigit()
                        }
                        .font(.system(size: 13))
                    }
                    if rows.count > 5 {
                        Text("还有 \(rows.count - 5) 项，共 \(Format.bytes(rows.dropFirst(5).reduce(0) { $0 + $1.bytes }))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            Button("按整个文件夹清理这 \(rows.count) 项…") {
                pendingPlan = wholePlan(rows)
            }
            .buttonStyle(.borderedProminent)

            HStack(spacing: 6) {
                Button("AI 分析 \(rows.count) 项") { rows.forEach { model.analyze(path: $0.path) } }
                    .controlSize(.small)
                Button("复制路径") { model.copy(rows.map(\.path).joined(separator: "\n")) }
                    .controlSize(.small)
                Button(allCustom ? "移出自定义清理项" : "加入自定义清理项") {
                    rows.forEach { model.toggleCustom($0.path) }
                }
                .controlSize(.small)
            }
        }
    }

    // MARK: - 单选

    @ViewBuilder
    private func single(_ row: DiskRow) -> some View {
        header(row)
        conclusion(row)
        gitCard(row)
    }

    private func header(_ row: DiskRow) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.name)
                .font(.title3.weight(.bold))
                .lineLimit(2)
            Text(PathUtil.display(row.path))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(row.path)
            // 每一块整体换行，不在数字中间折断（窄检查器里「−28.5 GB −19%」曾被拆成三行）。
            WrapLayout(spacing: 4, lineSpacing: 3) {
                Text(Format.bytes(row.bytes)).font(.callout.weight(.semibold)).monospacedDigit().fixedSize()
                if row.isSkipped || row.hiddenSkipped > 0 || (row.delta ?? 0) != 0 || row.isNew {
                    HStack(spacing: 4) {
                        Text("· 较上次快照")
                        deltaText(row)
                    }
                    .fixedSize()
                }
                if row.hiddenSkipped > 0, !row.isSkipped {
                    Button("另有 \(Format.bytes(row.hiddenSkipped)) 未授权跳过") { model.focusPermissionSettings() }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("这次扫描没有完全磁盘访问权限，其中这部分没有扫到，不计入变化；点击去授权")
                        .fixedSize()
                }
                Text("· \(Format.relative(epoch: row.newest))修改").fixedSize()
                if model.isCustom(row.path) {
                    HStack(spacing: 4) {
                        Text("·")
                        Tag(text: "自定义清理项", tint: .orange)
                    }
                    .fixedSize()
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func deltaText(_ row: DiskRow) -> some View {
        if row.isSkipped {
            Button("未授权跳过") { model.focusPermissionSettings() }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("这次扫描没有完全磁盘访问权限，跳过了它；点击去授权")
        } else if let delta = row.delta {
            let percent = Format.changePercent(delta, from: row.percentBase)
                .map { " " + $0 } ?? ""
            Text((delta > 0 ? "+" + Format.bytes(delta) : (delta < 0 ? "−" + Format.bytes(-delta) : "—")) + percent)
                .foregroundStyle(delta > 0 ? Color.red : (delta < 0 ? Color.green : Color.secondary))
                .monospacedDigit()
                .help("和 \(model.baselineLabel) 的快照比")
        } else if row.isNew {
            HStack(spacing: 4) {
                Text("+" + Format.bytes(row.bytes) + " " + (Format.changePercent(row.bytes, from: nil) ?? ""))
                    .foregroundStyle(Color.red)
                    .monospacedDigit()
                Tag(text: "新", tint: .orange)
            }
                .help("上次快照里没有，现在 ≥ \(Format.bytes(model.config.snapshotMinBytes))")
        } else {
            Text("—")
                .foregroundStyle(.secondary)
                .help("小于快照阈值，或变化不到 1 MB")
        }
    }

    @ViewBuilder
    private func conclusion(_ row: DiskRow) -> some View {
        let path = row.path
        let ai = model.aiResults[path]
        let repo = model.repository(containing: path)
        let isRepoRoot = repo?.worktree.path == path
        let isGitData = row.name == ".git" || model.gitStatus(for: path, in: listing.path)?.state == .repoData
        let folder = model.ruleFolders.first { $0.path == path }
        let inside = model.ruleFolders.filter { PathUtil.isAncestor(path, of: $0.path) }
        let running = model.aiRunning[path] != nil

        InspectorCard(title: "结论") {
            if running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在分析…").font(.callout)
                }
            } else if let ai {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        VerdictTag(verdict: ai.reply.verdict, large: true)
                        // 没展开时最多两行；旧结果或模型没守住字数时也不会撑满右侧。
                        Text(ai.reply.summary)
                            .font(.system(size: 14))
                            .lineLimit(expanded ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(ai.reply.summary)
                    }
                    if expanded {
                        VStack(alignment: .leading, spacing: 4) {
                            if !ai.reply.category.isEmpty { detailLine("是什么", ai.reply.category) }
                            if !ai.reply.source.isEmpty { detailLine("从哪来", ai.reply.source) }
                            if !ai.reply.impact.isEmpty { detailLine("删了会怎样", ai.reply.impact) }
                            if !ai.reply.reasons.isEmpty { detailLine("依据", ai.reply.reasons.joined(separator: "；")) }
                            Text("\(ai.backend) · \(String(format: "%.1f", ai.durationSeconds)) 秒 · \(Format.dateTime(ai.analyzedAt))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 6)
                        .overlay(alignment: .top) { Divider() }
                    }
                    HStack(spacing: 8) {
                        Button(expanded ? "收起依据" : "展开依据 ›") { expanded.toggle() }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)
                            .font(.callout)
                            .contentShape(Rectangle())
                        Spacer()
                        Button("重新分析") { model.analyze(path: path) }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tint)
                            .font(.callout)
                            .contentShape(Rectangle())
                    }
                    primaryAction(row: row, ai: ai, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: folder, inside: inside)
                    secondaryAction(row: row, ai: ai, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: folder, inside: inside)
                }
            } else if isRepoRoot, let repo {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Tag(text: repo.worktree.isMain ? "git" : "worktree", tint: .purple)
                        let dirty = repo.worktree.modifiedCount + repo.worktree.untrackedCount > 0
                        Tag(text: dirty ? "有修改" : "干净", tint: dirty ? .orange : .green)
                        Text(repoSuggestion(repo))
                            .font(.system(size: 14))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    primaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: folder, inside: inside)
                    secondaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: folder, inside: inside)
                }
            } else if isGitData {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Tag(text: "不能单独删", tint: .red)
                        Text("提交历史和对象库，不能单独删").font(.system(size: 14))
                    }
                }
            } else if let folder {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Tag(text: "可清理", tint: .blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(folderLine(folder)).font(.system(size: 14))
                            if let note = folder.note {
                                Text(note).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    primaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: folder, inside: inside)
                    secondaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: folder, inside: inside)
                }
            } else if !inside.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Tag(text: "含可清理", tint: .blue)
                        Text("里面 \(inside.count) 个文件夹共 \(Format.bytes(inside.reduce(0) { $0 + model.defaultBytes(of: $1) }))（\(titles(inside))）")
                            .font(.system(size: 14))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    primaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: nil, inside: inside)
                    secondaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: nil, inside: inside)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("没有规则命中，也还没做 AI 分析")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Button("AI 分析") { model.analyze(path: path) }
                            .buttonStyle(.borderedProminent)
                        secondaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: nil, inside: [])
                    }
                }
            }
        }
    }

    private func detailLine(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Text(label + "：").font(.callout.weight(.semibold))
            Text(value).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func primaryAction(
        row: DiskRow, ai: AIAnalysisResult?, repo: AppModel.RepositoryContext?, isRepoRoot: Bool,
        isGitData: Bool, folder: CleanupFolder?, inside: [CleanupFolder]
    ) -> some View {
        let path = row.path
        if let ai, ai.reply.verdict == .forbid {
            EmptyView()
        } else if isGitData {
            EmptyView()
        } else if isRepoRoot, let repo {
            Button(repo.worktree.isMain ? "在 Git 页处理…" : "在 Git 页移除…") {
                model.focusGit(worktree: repo.worktree.path)
            }
            .buttonStyle(.borderedProminent)
        } else if let folder {
            Button(folder.allowWhole && folder.partialPaths.isEmpty
                   ? "清理这个文件夹（\(Format.bytes(folder.wholeBytes))）…"
                   : "清理其中的 \(Format.bytes(model.defaultBytes(of: folder)))…") {
                model.openCleanup(scope: folder.path)
            }
            .buttonStyle(.borderedProminent)
        } else if !inside.isEmpty {
            Button("清理其中的 \(Format.bytes(inside.reduce(0) { $0 + model.defaultBytes(of: $1) }))…") {
                model.openCleanup(scope: path)
            }
            .buttonStyle(.borderedProminent)
        } else if let ai, ai.reply.verdict == .delete {
            Button("按 AI 建议删除…") {
                pendingPlan = CleanupPlan(title: "按 AI 建议清理", items: [PlanItem(
                    id: "path:" + path, title: row.name, ruleID: nil, action: .removePath(path),
                    estimatedBytes: row.bytes, risk: .review, reason: "AI 分析：" + ai.reply.summary, alwaysDelete: false
                )])
            }
            .buttonStyle(.borderedProminent)
        } else if ai == nil, !isRepoRoot {
            Button("AI 分析") { model.analyze(path: path) }
                .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private func secondaryAction(
        row: DiskRow, ai: AIAnalysisResult?, repo: AppModel.RepositoryContext?, isRepoRoot: Bool,
        isGitData: Bool, folder: CleanupFolder?, inside: [CleanupFolder]
    ) -> some View {
        let path = row.path
        let canCustom = row.isDirectory && !isRepoRoot && !isGitData && ai?.reply.verdict != .forbid
        if canCustom {
            HStack(spacing: 6) {
                Button(model.isCustom(path) ? "移出自定义清理项" : "加入自定义清理项") {
                    model.toggleCustom(path)
                }
                .controlSize(.small)
                if folder == nil, inside.isEmpty, ai?.reply.verdict != .delete {
                    Button("整个删除…") {
                        pendingPlan = CleanupPlan(title: "整个删除", items: [PlanItem(
                            id: "path:" + path, title: row.name, ruleID: nil, action: .removePath(path),
                            estimatedBytes: row.bytes, risk: .review, reason: "手动选择一个文件夹整个删除", alwaysDelete: false
                        )])
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func repoSuggestion(_ repo: AppModel.RepositoryContext) -> String {
        if let suggestion = model.report?.suggestions.first(where: {
            $0.gitOperation != nil && ($0.path == repo.worktree.path || ($0.path.map { PathUtil.isSameOrAncestor(repo.worktree.path, of: $0) } ?? false))
        }) {
            return suggestion.detail
        }
        return "按仓库处理：删除前会向远端核实未推送的提交、备份未跟踪文件"
    }

    private func folderLine(_ folder: CleanupFolder) -> String {
        if folder.partialPaths.isEmpty {
            return "\(folder.ruleTitle)：整个文件夹 \(Format.bytes(folder.wholeBytes))"
        }
        return "\(folder.ruleTitle)：\(partialDescription(folder)) \(Format.bytes(folder.partialBytes))"
    }

    private func partialDescription(_ folder: CleanupFolder) -> String {
        guard let rule = model.engine?.rules.rule(id: folder.ruleID) else { return "只清旧的" }
        switch rule.target {
        case .aged(let target): return "只清 \(target.olderThanDays) 天没更新的"
        case .versioned: return "只清旧版本"
        default: return "只清旧的"
        }
    }

    private func titles(_ folders: [CleanupFolder]) -> String {
        let names = Array(Set(folders.map(\.ruleTitle))).sorted()
        return names.prefix(2).joined(separator: "、") + (names.count > 2 ? " 等" : "")
    }

    // MARK: - Git 卡片

    @ViewBuilder
    private func gitCard(_ row: DiskRow) -> some View {
        if let repo = model.repository(containing: row.path), repo.worktree.path != row.path,
           let status = model.gitStatus(for: row.path, in: listing.path) ?? (row.name == ".git" ? GitEntryStatus(state: .repoData) : nil) {
            InspectorCard(title: "GIT") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        Tag(text: statusText(status), tint: statusTint(status))
                        Text(statusDescription(status, path: row.path))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 4) {
                        Text("所在仓库").font(.callout).foregroundStyle(.secondary)
                        Button("\(PathUtil.lastComponent(repo.worktree.path))（\(repo.worktree.branch ?? "detached")）›") {
                            model.focusGit(worktree: repo.worktree.path)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .contentShape(Rectangle())
                    }
                }
            }
        }
    }

    private func statusText(_ status: GitEntryStatus) -> String {
        switch status.state {
        case .modified: "有修改 \(status.count)"
        case .untracked: "未跟踪"
        case .ignored: "已忽略"
        case .repoData: "仓库数据"
        }
    }

    private func statusTint(_ status: GitEntryStatus) -> Color {
        switch status.state {
        case .modified: .orange
        case .untracked: .blue
        case .ignored: .green
        case .repoData: .secondary
        }
    }

    private func statusDescription(_ status: GitEntryStatus, path: String) -> String {
        switch status.state {
        case .modified:
            return "\(status.count) 个文件有未提交修改，删了会丢"
        case .untracked:
            return "没被 git 记录，删了没法从仓库恢复"
        case .ignored:
            if let repo = model.repository(containing: path),
               let source = model.ignoreSource(for: path, repoRoot: repo.worktree.path) {
                return "命中 \(source)：构建产物，重新构建即可"
            }
            return "在 .gitignore 里，多是构建产物"
        case .repoData:
            return "提交历史和对象库，不能单独删"
        }
    }

    private func wholePlan(_ rows: [DiskRow]) -> CleanupPlan {
        CleanupPlan(title: "按整个文件夹清理", items: rows.map { row in
            PlanItem(
                id: "path:" + row.path, title: row.name, ruleID: nil, action: .removePath(row.path),
                estimatedBytes: row.bytes, risk: .review, reason: "在磁盘页选择", alwaysDelete: false
            )
        })
    }
}

private struct InspectorCard<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 12).weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.cardSurface, in: RoundedRectangle(cornerRadius: 10))
    }
}
