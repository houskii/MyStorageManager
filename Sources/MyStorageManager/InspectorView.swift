import MSMCore
import SwiftUI

/// 磁盘页右侧检查器：结论优先。多选只列最大的几项；单选按 AI → 仓库 → .git → 规则 → 无结论展开。
struct InspectorView: View {
    @Environment(AppModel.self) private var model
    var selectedRows: [DiskRow]
    var period: DiskPeriod
    var totalAdded: Int64
    var moveSelection: (Int) -> Void
    var locate: (String) -> Void
    var close: () -> Void

    @State private var expanded = false
    @State private var pendingPlan: CleanupPlan?
    @State private var history: [CleanupHistoryHit] = []

    private var focusRow: DiskRow? {
        selectedRows.count == 1 ? selectedRows[0] : nil
    }

    private var focusPath: String { focusRow?.path ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Text("目录详情").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("定位") { locate(focusPath) }
                    .disabled(focusRow == nil)
                    .foregroundStyle(DiskStyle.accent)
                Button { move(-1) } label: { Image(systemName: "chevron.up") }.help("上一项")
                Button { move(1) } label: { Image(systemName: "chevron.down") }.help("下一项")
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.07), in: Circle())
                }
                .help("关闭详情")
            }
            .font(.system(size: 12))
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .frame(height: 40)
            Divider().opacity(0.45)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if selectedRows.count > 1 {
                        multiSelection
                    } else if let row = focusRow {
                        single(row)
                    } else {
                        Text("点击目录的占用或变化查看详情")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let row = focusRow, !period.historical, !row.removed {
                Divider().opacity(0.45)
                HStack(spacing: 8) {
                    if model.canQueueForCleanup(row) {
                        let queued = model.isQueuedForCleanup(row.path)
                        Button {
                            if queued { model.removeFromCleanupQueue([row.path]) }
                            else { model.addToCleanupQueue([row]) }
                        } label: {
                            Label(queued ? "移出待清理" : "加入待清理", systemImage: queued ? "minus.circle" : "plus.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(GlassButtonStyle(tone: queued ? .subtle : .amber, compact: true))
                    }
                    Button {
                        model.reveal(row.path)
                    } label: {
                        Label("Finder", systemImage: "folder")
                    }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                    Button {
                        model.copy(row.path)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(GlassButtonStyle(tone: .subtle, compact: true))
                    .help("复制路径")
                }
                .padding(12)
            }
        }
        .glassSurface(cornerRadius: SpatialMetrics.panelRadius, material: .thickMaterial, elevated: true)
        .task(id: "\(focusPath)|\(model.runs.first?.id ?? 0)|\(period.to?.id ?? 0)") {
            expanded = false
            history = []
            guard !period.historical, focusRow?.removed == false else { return }
            if let row = focusRow, let repo = model.repository(containing: row.path), repo.worktree.path != row.path {
                model.loadGitStatuses(for: PathUtil.parent(row.path))
                model.loadIgnoreSource(for: row.path, repoRoot: repo.worktree.path)
            }
            guard !focusPath.isEmpty, let store = model.readerCleanups else { return }
            let path = focusPath
            let hits = await Task.detached {
                let completed = Set(((try? store.runs(limit: -1)) ?? []).filter { !$0.isRunning }.map(\.id))
                let all = ((try? store.history(for: path)) ?? []).filter {
                    $0.relation != .contains && $0.removedBytes > 0 && completed.contains($0.runID)
                }
                return all.filter { hit in
                    !all.contains { $0.runID == hit.runID && PathUtil.isAncestor($0.path, of: hit.path) }
                }
            }.value
            if !Task.isCancelled { history = hits }
        }
        .sheet(item: Binding(get: { pendingPlan.map(PlanBox.init) }, set: { pendingPlan = $0?.plan })) { box in
            PlanConfirmSheet(plan: box.plan)
        }
    }

    private func move(_ step: Int) {
        moveSelection(step)
    }

    // MARK: - 多选

    private var multiSelection: some View {
        let rows = selectedRows.filter { r in !selectedRows.contains { PathUtil.isAncestor($0.path, of: r.path) } }.sorted { $0.bytes > $1.bytes }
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

            Button("复制路径") { model.copy(rows.map(\.path).joined(separator: "\n")) }
            if !period.historical && !selectedRows.contains(where: \.removed) {
                let eligible = rows.filter { model.canQueueForCleanup($0) }
                if !eligible.isEmpty {
                    let allQueued = eligible.allSatisfy { model.isQueuedForCleanup($0.path) }
                    Button(allQueued ? "移出待清理清单" : "加入待清理清单（\(eligible.count) 项）") {
                        if allQueued { model.removeFromCleanupQueue(eligible.map(\.path)) }
                        else { model.addToCleanupQueue(eligible) }
                    }
                    .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
                }
                Button("AI 分析 \(rows.count) 项") { rows.forEach { model.analyze(path: $0.path) } }
                if eligible.count == rows.count {
                    if rows.allSatisfy(\.isDirectory) {
                        Button(allCustom ? "移出自定义清理项" : "设为自定义清理项…") {
                            if allCustom { rows.forEach { model.toggleCustom($0.path) } }
                            else { model.editRules(rows.filter { !model.isCustom($0.path) }.map(\.path)) }
                        }
                    }
                    Button("立即清理这 \(rows.count) 项…") { pendingPlan = model.diskPlan(rows) }
                }
            }
        }
    }

    @ViewBuilder
    private func single(_ row: DiskRow) -> some View {
        HStack(spacing: 9) {
            Image(systemName: row.isDirectory ? "folder.fill" : "doc.fill")
                .font(.system(size: 23)).foregroundStyle(DiskStyle.tone(row.name).gradient)
            Text(row.name).font(.system(size: 18, weight: .bold)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            if !period.historical && !row.removed {
                let locked = model.isLocked(row.path)
                let permanent = ProtectedPaths.permanentLock(row.path)
                Button { model.toggleLock(row.path) } label: {
                    Image(systemName: locked ? "lock.fill" : "lock.open")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(locked ? WorkspaceStyle.accent : Color.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color.primary.opacity(0.06), in: Circle())
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .help(permanent ? "永久保护此目录，子项可单独管理" : (locked ? "解除保护" : "添加保护锁，阻止修改和删除"))
                .disabled(permanent || model.lockBusy || model.isCleaning)
            }
            let watched = model.isWatched(row.path)
            Button { model.toggleWatch(row.path) } label: {
                Image(systemName: watched ? "star.fill" : "star")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(watched ? Color.orange : Color.secondary)
                    .frame(width: 28, height: 28)
                    .background(Color.primary.opacity(0.06), in: Circle())
                    .overlay(Circle().strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help(watched ? "取消关注" : "加入我的关注")
        }.padding(.top, 6)
        Text(row.path).font(.system(size: 11)).foregroundStyle(.secondary)
            .lineLimit(2).truncationMode(.middle).textSelection(.enabled).help(row.path)

        // 双列等宽数值玻璃卡片（对齐原型：当前占用 | 周期增量）
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("当前占用")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(row.isSkipped ? "—" : Format.bytes(row.bytes))
                    .font(.system(size: 17, weight: .bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: SpatialMetrics.innerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SpatialMetrics.innerRadius, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 3) {
                Text(period.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                DiskDelta(row: row)
                    .font(.system(size: 14, weight: .bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: SpatialMetrics.innerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SpatialMetrics.innerRadius, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
        }
        .padding(.vertical, 2)

        HStack {
            Text(period.from == nil ? "本次新增 —" : "本次新增 " + (totalAdded > 0 ? DiskPeriod.signed(totalAdded) : "0 B"))
            Spacer()
            Text("新增占比 " + DiskPeriod.addedShareText(DiskPeriod.addedShare(row.delta, totalAdded: totalAdded)))
                .help(DiskPeriod.addedShareHelp(delta: row.delta, totalAdded: totalAdded, hasPeriod: period.from != nil))
        }.font(.system(size: 11)).foregroundStyle(.secondary)
        if row.hiddenSkipped > 0 { Text("变化已扣除跳过的 \(Format.bytes(row.hiddenSkipped))").font(.caption) }
        if row.removed {
            Text("该路径在终点快照中已不存在。").foregroundStyle(.secondary)
        } else if period.historical {
            Text("历史快照只供查看。退出对比后可操作当前目录。").foregroundStyle(.secondary)
        } else if row.isSkipped {
            Button("未采集，查看权限和排除设置") { model.focusPermissionSettings() }
        } else {
            if let advice = model.advice, advice.session.id == period.to?.id, advice.from == period.from?.id,
               let evidence = advice.evidence.first(where: { $0.path == row.path }) {
                Text(evidence.suggestion).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            conclusion(row)
            gitCard(row)
            InspectorCard(title: "清理历史") {
                if let latest = history.max(by: { $0.date < $1.date }) {
                    HStack {
                        Text("累计 \(Set(history.map(\.runID)).count) 次")
                        Spacer()
                        Text(Format.bytes(history.reduce(0) { $0 + $1.removedBytes }))
                    }.fontWeight(.semibold)
                    Text("最近一次  " + Format.dateTime(latest.date)).font(.caption).foregroundStyle(.secondary)
                } else { Text("暂无实测移除记录").foregroundStyle(.secondary) }
                Button("查看清理记录  →") { model.navigate(page: .history) }.buttonStyle(.link)
            }
        }
    }

    @ViewBuilder
    private func conclusion(_ row: DiskRow) -> some View {
        let path = row.path
        let ai = model.aiResults[path]
        let repo = model.repository(containing: path)
        let isRepoRoot = repo?.worktree.path == path
        let isGitData = row.name == ".git" || model.gitStatus(for: path, in: PathUtil.parent(row.path))?.state == .repoData
        let folder = model.ruleFolders.first { $0.path == path }
        let inside = model.ruleFolders.filter { PathUtil.isAncestor(path, of: $0.path) }
        let running = model.aiRunning[path] != nil

        InspectorCard(title: "清理建议") {
            if running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在分析…").font(.callout)
                }
            } else if let ai {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Tag(text: ai.reply.verdict.title, tint: .indigo)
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
                        Tag(text: dirty ? "有修改" : "干净", tint: dirty ? .orange : .blue)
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
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Button("AI 分析") { model.analyze(path: path) }
                                .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
                            if model.canQueueForCleanup(row) {
                                let queued = model.isQueuedForCleanup(path)
                                Button(queued ? "移出待清理" : "加入待清理") {
                                    if queued { model.removeFromCleanupQueue([path]) }
                                    else { model.addToCleanupQueue([row]) }
                                }
                            }
                        }
                        secondaryAction(row: row, ai: nil, repo: repo, isRepoRoot: isRepoRoot, isGitData: isGitData, folder: nil, inside: [], showQueueButton: false)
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
        if model.isLocked(path) {
            Label(ProtectedPaths.permanentLock(path) ? "永久保护目录本身，子项可单独清理" : "已保护，不参与清理", systemImage: "lock.fill")
                .font(.callout).foregroundStyle(.secondary)
        } else if let ai, ai.reply.verdict == .forbid {
            EmptyView()
        } else if isGitData {
            EmptyView()
        } else if isRepoRoot, let repo {
            Button(repo.worktree.isMain ? "在 Git 页处理…" : "在 Git 页移除…") {
                model.focusGit(worktree: repo.worktree.path)
            }
            .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
        } else if let folder {
            Button(folder.allowWhole && folder.partialPaths.isEmpty
                   ? "清理这个文件夹（\(Format.bytes(folder.wholeBytes))）…"
                   : "清理其中的 \(Format.bytes(model.defaultBytes(of: folder)))…") {
                model.openCleanup(scope: folder.path)
            }
            .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
        } else if !inside.isEmpty {
            Button("清理其中的 \(Format.bytes(inside.reduce(0) { $0 + model.defaultBytes(of: $1) }))…") {
                model.openCleanup(scope: path)
            }
            .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
        } else if let ai, ai.reply.verdict == .delete {
            Button("按 AI 建议删除…") {
                pendingPlan = CleanupPlan(title: "按 AI 建议清理", items: [PlanItem(
                    id: "path:" + path, title: row.name, ruleID: nil, action: .removePath(path),
                    estimatedBytes: row.bytes, risk: .review, reason: "AI 分析：" + ai.reply.summary, alwaysDelete: false
                )])
            }
            .buttonStyle(GlassButtonStyle(tone: .amber, compact: true))
        } else if ai == nil, !isRepoRoot {
            Button("AI 分析") { model.analyze(path: path) }
                .buttonStyle(GlassButtonStyle(tone: .accent, compact: true))
        }
    }

    @ViewBuilder
    private func secondaryAction(
        row: DiskRow, ai: AIAnalysisResult?, repo: AppModel.RepositoryContext?, isRepoRoot: Bool,
        isGitData: Bool, folder: CleanupFolder?, inside: [CleanupFolder], showQueueButton: Bool = true
    ) -> some View {
        let path = row.path
        let canQueue = model.canQueueForCleanup(row) && !isRepoRoot && !isGitData
        let canCustom = row.isDirectory && canQueue
        if canQueue {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    if showQueueButton {
                        let queued = model.isQueuedForCleanup(path)
                        Button(queued ? "移出待清理" : "加入待清理") {
                            if queued { model.removeFromCleanupQueue([path]) }
                            else { model.addToCleanupQueue([row]) }
                        }
                        .controlSize(.small)
                    }
                    if folder == nil, inside.isEmpty, ai?.reply.verdict != .delete {
                        Button(row.isDirectory ? "整个删除…" : "立即删除…") {
                            pendingPlan = CleanupPlan(title: row.isDirectory ? "整个删除" : "删除文件", items: [PlanItem(
                                id: "path:" + path, title: row.name, ruleID: nil, action: .removePath(path),
                                estimatedBytes: row.bytes, risk: .review, reason: "手动选择删除", alwaysDelete: false
                            )])
                        }
                        .controlSize(.small)
                    }
                }
                if canCustom {
                    HStack(spacing: 6) {
                        if model.isCustom(path) { Button("编辑规则") { model.editRules([path]) }.controlSize(.small) }
                        Button(model.isCustom(path) ? "移出自定义清理项" : "自定义清理项…") {
                            model.toggleCustom(path)
                        }
                        .controlSize(.small)
                    }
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
           let status = model.gitStatus(for: row.path, in: PathUtil.parent(row.path)) ?? (row.name == ".git" ? GitEntryStatus(state: .repoData) : nil) {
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
        case .ignored: .blue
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
        .padding(11)
        .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: SpatialMetrics.innerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: SpatialMetrics.innerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }
}
