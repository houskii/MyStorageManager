import Foundation

public struct Contributor: Codable, Hashable, Sendable {
    public var name: String
    public var delta: Int64
}

public struct GrowthFinding: Codable, Identifiable, Hashable, Sendable {
    public enum Status: String, Codable, Sendable {
        case added, removed, grew, shrank

        public var title: String {
            switch self {
            case .added: "新增"
            case .removed: "已消失"
            case .grew: "增长"
            case .shrank: "减少"
            }
        }
    }

    public var id: String { path + (isResidual ? "#其他" : "") }
    public var path: String
    public var before: Int64
    public var after: Int64
    public var delta: Int64
    public var status: Status
    /// 父目录下多个小变化的合计（单个都不够阈值）。
    public var isResidual: Bool
    public var contributors: [Contributor]
    public var ruleIDs: [String]
    public var ruleTitles: [String]
    public var history: [CleanupHistoryHit]
    public var gitRepo: String?
}

public struct Suggestion: Codable, Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// 有现成规则可以清。
        case rule
        /// 清过又涨回来了，建议改成保留策略或接受常驻。
        case regrowth
        /// 新出现的大目录，没有规则覆盖。
        case uncovered
        /// git 仓库相关。
        case git
        case trash
    }

    public var id: String
    public var kind: Kind
    public var title: String
    public var detail: String
    public var path: String?
    public var ruleID: String?
    public var gitOperation: GitOperation?
    public var estimatedBytes: Int64
}

/// 清理过、之后又长回来的路径。
public struct RegrowthEntry: Codable, Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    public var timesCleaned: Int
    public var lastCleaned: Date
    public var lastRemovedBytes: Int64
    public var totalRemovedBytes: Int64
    public var currentBytes: Int64
    /// 当前内容里最后修改早于上次清理的部分：那次清理其实没有删掉它们。
    public var survivedBytes: Int64
    public var sources: [String]
    public var ruleIDs: [String]

    /// 清理之后新长出来的量。
    public var regrownBytes: Int64 { max(0, currentBytes - survivedBytes) }

    /// 当前大小相对上次清理量的比例。
    public var regrowthRatio: Double { lastRemovedBytes > 0 ? Double(currentBytes) / Double(lastRemovedBytes) : 0 }
}

public struct ScanReport: Codable, Sendable {
    public var root: String
    public var from: ScanSession?
    public var to: ScanSession
    public var scannedDelta: Int64
    /// 卷已用空间的变化；与 scannedDelta 的差来自扫描范围之外（系统数据、其他目录）。
    public var volumeUsedDelta: Int64?
    public var cleanupsBetween: [CleanupRunRecord]
    public var growth: [GrowthFinding]
    public var shrink: [GrowthFinding]
    public var regrowth: [RegrowthEntry]
    public var suggestions: [Suggestion]

    public var cleanedBetweenBytes: Int64 { cleanupsBetween.reduce(0) { $0 + $1.removedBytes } }
}

/// 两次快照之间的差异归因 + 历史清理对照 + 建议。
public struct ReportBuilder {
    let engine: Engine

    init(engine: Engine) { self.engine = engine }

    public func defaultRoot() throws -> String? {
        let roots = try engine.cache.roots().map(\.path)
        let preferred = engine.config.scanRoots.map(PathUtil.normalize)
        return preferred.first { roots.contains($0) } ?? roots.min { $0.count < $1.count }
    }

    public func report(
        root rawRoot: String? = nil,
        from: ScanSession? = nil,
        to: ScanSession? = nil,
        evaluations: [RuleEvaluation]? = nil,
        inventory: GitInventory? = nil
    ) throws -> ScanReport {
        guard let root = try rawRoot.map(PathUtil.normalize) ?? defaultRoot() else { throw MSMError("还没有任何扫描记录，请先执行扫描") }
        guard let target = try to ?? engine.sessions.latest(root: root) else { throw MSMError("\(PathUtil.display(root)) 还没有扫描快照") }
        let base = try from ?? engine.sessions.previous(of: target)
        let after = try engine.sessions.entries(of: target.id)
        let before = try base.map { try engine.sessions.entries(of: $0.id) } ?? [:]

        let rules = engine.rules.effectiveRules()
        let ruleTargets = engine.rules.ruleTargets()
        let historyItems = try engine.cleanups.successfulItems()
        let gitRoots = ((try? engine.cache.flaggedNodes(.gitRoot)) ?? []).map(\.path)

        var growth: [GrowthFinding] = []
        var shrink: [GrowthFinding] = []
        if base != nil {
            let threshold = engine.config.reportMinDeltaBytes
            let attribution = Attribution(before: before, after: after, threshold: threshold)
            growth = attribution.findings(root: target.root, sign: 1)
            shrink = attribution.findings(root: target.root, sign: -1)
            func enrich(_ finding: GrowthFinding) -> GrowthFinding {
                var copy = finding
                let matched = engine.rules.rulesCovering(path: finding.path, in: ruleTargets)
                copy.ruleIDs = matched.map(\.id)
                copy.ruleTitles = matched.map(\.title)
                copy.history = (try? engine.cleanups.history(for: finding.path, in: historyItems)) ?? []
                copy.gitRepo = gitRoots.filter { PathUtil.isSameOrAncestor($0, of: finding.path) }.max { $0.count < $1.count }
                return copy
            }
            growth = growth.map(enrich)
            shrink = shrink.map(enrich)
        }

        let cleanups = try base.map { try engine.cleanups.runs(between: $0.finishedAt, and: target.finishedAt) } ?? []
        var report = ScanReport(
            root: target.root,
            from: base,
            to: target,
            scannedDelta: base.map { target.totalBytes - $0.totalBytes } ?? 0,
            volumeUsedDelta: base.flatMap { $0.volumeTotal > 0 ? target.volumeUsed - $0.volumeUsed : nil },
            cleanupsBetween: cleanups,
            growth: growth,
            shrink: shrink,
            regrowth: regrowth(historyItems: historyItems, ruleTargets: ruleTargets),
            suggestions: []
        )
        report.suggestions = suggestions(for: report, rules: rules, evaluations: evaluations, inventory: inventory ?? engine.git.cachedInventory())
        return report
    }

    /// 按路径汇总历史清理，与扫描缓存里的当前大小对照。
    func regrowth(historyItems: [(item: CleanupItemRecord, date: Date, source: String)], ruleTargets: [(rule: CleanupRule, roots: [String])], minimumBytes: Int64? = nil) -> [RegrowthEntry] {
        var result: [RegrowthEntry] = []
        for (path, entries) in Dictionary(grouping: historyItems.filter { $0.item.kind == "path" }, by: \.item.path) {
            guard let latest = entries.max(by: { $0.date < $1.date }) else { continue }
            guard let node = try? engine.cache.node(path: path), node.totalBytes >= (minimumBytes ?? min(100_000_000, engine.config.reportMinDeltaBytes)) else { continue }
            let matched = engine.rules.rulesCovering(path: path, in: ruleTargets).map(\.id)
            result.append(RegrowthEntry(
                path: path, timesCleaned: entries.count, lastCleaned: latest.date, lastRemovedBytes: latest.item.removedBytes,
                totalRemovedBytes: entries.reduce(0) { $0 + $1.item.removedBytes }, currentBytes: node.totalBytes,
                survivedBytes: survivedBytes(under: node, before: Int64(latest.date.timeIntervalSince1970)),
                sources: Array(Set(entries.map(\.source))).sorted(), ruleIDs: matched
            ))
        }
        return result.sorted { $0.currentBytes > $1.currentBytes }
    }

    /// 子树里整体都早于 cutoff 的目录之和（逐层下钻，最多 6 层）。
    func survivedBytes(under node: CachedNode, before cutoff: Int64) -> Int64 {
        if node.newest > 0, node.newest < cutoff { return node.totalBytes }
        var total: Int64 = 0
        var queue: [(CachedNode, Int)] = [(node, 0)]
        while let (current, depth) = queue.popLast() {
            for child in (try? engine.cache.children(of: current.id)) ?? [] {
                if child.newest > 0, child.newest < cutoff {
                    total += child.totalBytes
                } else if depth < 6, child.totalBytes >= 10_000_000 {
                    queue.append((child, depth + 1))
                }
            }
        }
        return total
    }

    private func suggestions(for report: ScanReport, rules: [CleanupRule], evaluations: [RuleEvaluation]?, inventory: GitInventory?) -> [Suggestion] {
        var result: [Suggestion] = []
        var coveredRules = Set<String>()
        let evaluationByRule = Dictionary((evaluations ?? []).map { ($0.rule.id, $0) }, uniquingKeysWith: { a, _ in a })
        let ruleByID = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        for finding in report.growth where !finding.isResidual {
            let display = PathUtil.display(finding.path)
            let previous = finding.history.filter { $0.relation != .inside }.max { $0.date < $1.date }
            if let previous {
                let versioned = finding.ruleIDs.compactMap { ruleByID[$0] }.first { if case .versioned = $0.target { return true } else { return false } }
                var detail = "\(Format.dateTime(previous.date)) 清理过\(previous.source == "msm" ? "" : "（\(previous.source)）")，当时释放 \(Format.bytes(previous.removedBytes))；本次又增长 \(Format.delta(finding.delta))。"
                if let versioned, case .versioned(let target) = versioned.target {
                    detail += "整目录清理后会全部重新下载，建议改用「\(versioned.title)」的保留策略（\(target.policy.summary)），只清旧版本。"
                    coveredRules.insert(versioned.id)
                } else if previous.removedBytes > 0, finding.delta >= previous.removedBytes / 2 {
                    detail += "回涨很快，说明这是工作中常驻的缓存：反复清理只是用时间换空间，可以考虑接受它常驻，或只清理按时间过期的部分。"
                }
                result.append(Suggestion(
                    id: "regrowth:" + finding.path, kind: .regrowth, title: "\(display) 清理后又涨回来了",
                    detail: detail, path: finding.path, ruleID: versioned?.id, gitOperation: nil,
                    estimatedBytes: versioned.flatMap { evaluationByRule[$0.id]?.reclaimableBytes } ?? 0
                ))
            } else if let ruleID = finding.ruleIDs.first(where: { (evaluationByRule[$0]?.reclaimableBytes ?? 1) > 0 }), let rule = ruleByID[ruleID] {
                if coveredRules.insert(ruleID).inserted {
                    let reclaimable = evaluationByRule[ruleID]?.reclaimableBytes
                    result.append(Suggestion(
                        id: "rule:" + ruleID, kind: .rule, title: "\(display) 增长 \(Format.delta(finding.delta))，可用「\(rule.title)」清理",
                        detail: rule.summary + " " + rule.recovery, path: finding.path, ruleID: ruleID, gitOperation: nil,
                        estimatedBytes: reclaimable ?? 0
                    ))
                }
            } else if let repo = finding.gitRepo {
                result.append(Suggestion(
                    id: "git-growth:" + finding.path, kind: .git, title: "\(display) 增长 \(Format.delta(finding.delta))，来自 git 仓库",
                    detail: "属于 \(PathUtil.display(repo))。到 Git 页面查看该仓库的 worktree 与未推送状态。",
                    path: finding.path, ruleID: nil, gitOperation: nil, estimatedBytes: 0
                ))
            } else if finding.delta >= 1_000_000_000 {
                result.append(Suggestion(
                    id: "uncovered:" + finding.path, kind: .uncovered, title: "\(display) \(finding.status == .added ? "是新出现的" : "增长了") \(Format.delta(finding.delta))，没有规则覆盖",
                    detail: "在空间分析里确认来源；如果是可再生成的缓存，可以加入自定义清理项。",
                    path: finding.path, ruleID: nil, gitOperation: nil, estimatedBytes: 0
                ))
            }
        }

        for evaluation in (evaluations ?? []).sorted(by: { $0.reclaimableBytes > $1.reclaimableBytes })
        where evaluation.reclaimableBytes >= 500_000_000 && !coveredRules.contains(evaluation.rule.id) && evaluation.rule.risk != .risky {
            coveredRules.insert(evaluation.rule.id)
            let count = evaluation.removable.count
            result.append(Suggestion(
                id: "rule:" + evaluation.rule.id, kind: .rule,
                title: "「\(evaluation.rule.title)」可释放 \(Format.bytes(evaluation.reclaimableBytes))",
                detail: "\(count) 项待清理\(evaluation.keptBytes > 0 ? "，保留 \(Format.bytes(evaluation.keptBytes))" : "")。\(evaluation.rule.recovery)",
                path: nil, ruleID: evaluation.rule.id, gitOperation: nil, estimatedBytes: evaluation.reclaimableBytes
            ))
        }

        if let inventory {
            let now = Int64(Date().timeIntervalSince1970)
            for clone in inventory.allClones {
                let stale = clone.prunableWorktrees
                if !stale.isEmpty {
                    let bytes = stale.reduce(0) { $0 + $1.adminBytes }
                    result.append(Suggestion(
                        id: "git-prune:" + clone.commonDir, kind: .git,
                        title: "\(PathUtil.display(clone.mainWorktree ?? clone.commonDir)) 有 \(stale.count) 个失效的 worktree 登记",
                        detail: "目录已经不存在，git worktree prune 可回收登记目录（含 index）\(Format.bytes(bytes))。",
                        path: clone.commonDir, ruleID: nil, gitOperation: .pruneWorktrees(commonDir: clone.commonDir), estimatedBytes: bytes
                    ))
                }
                for worktree in clone.linkedWorktrees where worktree.exists && worktree.removalBlockers.isEmpty
                    && worktree.lastActivity > 0 && now - worktree.lastActivity > 21 * 86_400 && worktree.bytes >= 200_000_000 {
                    result.append(Suggestion(
                        id: "git-worktree:" + worktree.path, kind: .git,
                        title: "worktree \(PathUtil.display(worktree.path)) \(Format.relative(epoch: worktree.lastActivity))有改动后就没再动过",
                        detail: worktree.detached
                            ? "detached HEAD，没有独有提交，\(worktree.state.title)，占用 \(Format.bytes(worktree.bytes))。移除不会丢提交。"
                            : "分支 \(worktree.branch ?? "-")，\(worktree.state.title)，占用 \(Format.bytes(worktree.bytes))。移除不会删除分支。",
                        path: worktree.path, ruleID: nil, gitOperation: .removeWorktree(commonDir: clone.commonDir, worktree: worktree.path),
                        estimatedBytes: worktree.bytes + worktree.adminBytes
                    ))
                }
                if let main = clone.main, clone.deletionBlockers.isEmpty, main.lastActivity > 0, now - main.lastActivity > 60 * 86_400, clone.totalBytes >= 500_000_000 {
                    result.append(Suggestion(
                        id: "git-clone:" + clone.commonDir, kind: .git,
                        title: "仓库 \(PathUtil.display(main.path)) 最后一次改动在 \(Format.relative(epoch: main.lastActivity))，盘点未发现未推送提交",
                        detail: "占用 \(Format.bytes(clone.totalBytes))。可以考虑删除（会备份未跟踪文件），需要时再 depth=1 clone；执行前会用 ls-remote 向远端再次核实。",
                        path: main.path, ruleID: nil, gitOperation: .deleteClone(commonDir: clone.commonDir, worktree: main.path),
                        estimatedBytes: clone.totalBytes
                    ))
                }
            }
        }

        if let trash = try? engine.cache.node(path: PathUtil.home + "/.Trash"), trash.totalBytes >= 1_000_000_000 {
            result.append(Suggestion(
                id: "trash", kind: .trash, title: "废纸篓占用 \(Format.bytes(trash.totalBytes))",
                detail: "移入废纸篓的文件在清空前仍占用磁盘。", path: PathUtil.home + "/.Trash", ruleID: "system.trash",
                gitOperation: nil, estimatedBytes: trash.totalBytes
            ))
        }
        return result.sorted { $0.estimatedBytes > $1.estimatedBytes }
    }
}

/// 归因：从根开始往下找，若少数几个子目录就解释了大部分变化，就继续下钻；
/// 否则停在当前层级，把它作为来源报告（并附上主要贡献的子目录）。
struct Attribution {
    let before: [String: SnapshotEntry]
    let after: [String: SnapshotEntry]
    let threshold: Int64
    let children: [String: [String]]

    init(before: [String: SnapshotEntry], after: [String: SnapshotEntry], threshold: Int64) {
        self.before = before
        self.after = after
        self.threshold = threshold
        var children: [String: [String]] = [:]
        for path in Set(before.keys).union(after.keys) {
            // "/" 的父目录还是 "/"：不能把它挂成自己的子项，否则从根开始归因会无限递归（扫描根是 / 时启动即崩溃）。
            let parent = PathUtil.parent(path)
            guard parent != path else { continue }
            children[parent, default: []].append(path)
        }
        self.children = children
    }

    func delta(_ path: String) -> Int64 { (after[path]?.bytes ?? 0) - (before[path]?.bytes ?? 0) }

    func findings(root: String, sign: Int64) -> [GrowthFinding] {
        var result: [GrowthFinding] = []
        visit(root, sign: sign, into: &result)
        return result.sorted { abs($0.delta) > abs($1.delta) }
    }

    private func visit(_ path: String, sign: Int64, into result: inout [GrowthFinding]) {
        let total = delta(path) * sign
        guard total >= threshold else { return }
        let kids = (children[path] ?? [])
            .map { ($0, delta($0) * sign) }
            .filter { $0.1 >= threshold }
            .sorted { $0.1 > $1.1 }
        let explained = kids.reduce(0) { $0 + $1.1 }
        if kids.isEmpty || explained * 2 < total {
            result.append(finding(path, residual: false, amount: nil))
            return
        }
        for (kid, _) in kids { visit(kid, sign: sign, into: &result) }
        let rest = total - explained
        if rest >= threshold {
            result.append(finding(path, residual: true, amount: rest * sign))
        }
    }

    private func finding(_ path: String, residual: Bool, amount: Int64?) -> GrowthFinding {
        let beforeBytes = before[path]?.bytes ?? 0
        let afterBytes = after[path]?.bytes ?? 0
        let d = amount ?? (afterBytes - beforeBytes)
        let status: GrowthFinding.Status
        if before[path] == nil { status = .added } else if after[path] == nil { status = .removed } else { status = d >= 0 ? .grew : .shrank }
        let contributors = (children[path] ?? [])
            .map { Contributor(name: PathUtil.lastComponent($0), delta: delta($0)) }
            .filter { $0.delta != 0 && ($0.delta > 0) == (d > 0) }
            .sorted { abs($0.delta) > abs($1.delta) }
            .prefix(5)
        return GrowthFinding(
            path: path, before: beforeBytes, after: afterBytes, delta: d, status: residual ? (d >= 0 ? .grew : .shrank) : status,
            isResidual: residual, contributors: Array(contributors), ruleIDs: [], ruleTitles: [], history: [], gitRepo: nil
        )
    }
}
