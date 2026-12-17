import Foundation
import MSMCore

struct Commands {
    let engine: Engine
    let args: Arguments

    private var target: String? { args.positional.count > 1 ? args.positional[1] : nil }

    // MARK: - scan

    func scan() throws {
        let paths = args.positional.count > 1 ? Array(args.positional.dropFirst()) : engine.config.scanRoots
        var outcomes: [ScanOutcome] = []
        for path in paths {
            let outcome = try engine.scanner.scan(path: path, forceFull: args.has("--full")) { progress in
                let counts = progress.directories > 0 ? " · \(progress.directories) 个目录 · \(progress.files) 个文件 · \(Format.bytes(progress.bytes))" : ""
                Out.status("\(progress.phase)\(counts) · \(Format.duration(progress.elapsed))")
            }
            Out.clearStatus()
            outcomes.append(outcome)
            guard !args.json else { continue }
            let mode = outcome.mode == .full ? "全量扫描" : "增量刷新"
            Out.line("✓ \(PathUtil.display(outcome.path))  \(mode) · \(Format.bytes(outcome.totalBytes)) · \(outcome.totalFiles) 个文件 · 读取 \(outcome.directoriesRead) 个目录 · 用时 \(Format.duration(outcome.duration))")
            Out.line("  \(outcome.reason)")
            if let session = outcome.session, let previous = try engine.sessions.previous(of: session) {
                let delta = session.totalBytes - previous.totalBytes
                Out.line("  较上次（\(Format.relative(previous.finishedAt))）：\(Format.delta(delta))；卷已用 \(Format.delta(session.volumeUsed - previous.volumeUsed))，可用 \(Format.bytes(session.volumeFree))")
                if let report = try? engine.reports.report(root: session.root, from: previous, to: session), !report.growth.isEmpty {
                    Out.line("  主要增长：")
                    for finding in report.growth.prefix(5) {
                        Out.line("    \(Out.pad(Format.delta(finding.delta), 10, right: true))  \(PathUtil.display(finding.path))\(finding.isResidual ? "（其他零散变化）" : "")")
                    }
                    Out.line("  运行 msm report 查看完整对比与建议")
                }
            }
        }
        if args.json { try Out.json(outcomes) }
    }

    // MARK: - ls

    func liveListing() throws {
        let path = PathUtil.normalize(target ?? "~")
        guard let node = try engine.cache.node(path: path) else {
            throw SnapshotQueryError.unavailable("\(PathUtil.display(path)) 不在扫描缓存中，先运行 msm scan \(PathUtil.display(path))")
        }
        let lineage = try engine.cache.lineage(of: node.id)
        let children = try engine.cache.children(of: node.id, limit: args.int("--top") ?? 30)
        let bigFiles = try engine.cache.bigFiles(of: node.id)
        if args.json {
            struct Listing: Encodable {
                var path: String
                var node: CachedNode
                var lineage: [CachedNode]
                var children: [CachedNode]
                var bigFiles: [BigFile]
            }
            try Out.json(Listing(path: path, node: node, lineage: lineage, children: children, bigFiles: bigFiles))
            return
        }

        var crumbs: [String] = []
        var parentBytes: Int64?
        var crumbPath = ""
        for (index, item) in lineage.enumerated() {
            crumbPath = index == 0 ? item.name : PathUtil.join(crumbPath, item.name)
            let label = index == 0 ? PathUtil.display(item.name) : item.name
            let share = parentBytes.map { " \(Format.percent(item.totalBytes, of: $0))" } ?? ""
            crumbs.append("\(label) \(Format.bytes(item.totalBytes))\(share)")
            parentBytes = item.totalBytes
        }
        Out.line(crumbs.joined(separator: " › "))
        if let root = try engine.cache.root(containing: path), let scanAt = root.scanAt {
            Out.line("缓存于 \(Format.relative(scanAt))（\(Format.dateTime(scanAt))），msm scan \(PathUtil.display(root.path)) 可增量刷新")
        }
        Out.line()
        Out.line("\(Out.pad("大小", 10, right: true))  \(Out.pad("占父目录", 8, right: true))  \(Out.pad("", 20))  \(Out.pad("最近修改", 10))  名称")
        for child in children {
            var flags: [String] = []
            if child.nodeFlags.contains(.gitRoot) { flags.append(child.nodeFlags.contains(.gitLink) ? "git worktree" : "git") }
            if child.nodeFlags.contains(.skipped) { flags.append("隐私跳过") }
            if child.nodeFlags.contains(.denied) { flags.append("无权限") }
            if child.nodeFlags.contains(.mountPoint) { flags.append("挂载点") }
            let flagText = flags.isEmpty ? "" : "  [\(flags.joined(separator: ", "))]"
            Out.line("\(Out.pad(Format.bytes(child.totalBytes), 10, right: true))  \(Out.pad(Format.percent(child.totalBytes, of: node.totalBytes), 8, right: true))  \(Out.bar(child.totalBytes, of: node.totalBytes))  \(Out.pad(Format.relative(epoch: child.newest), 10))  \(child.name)/\(flagText)")
        }
        for file in bigFiles.prefix(10) {
            Out.line("\(Out.pad(Format.bytes(file.bytes), 10, right: true))  \(Out.pad(Format.percent(file.bytes, of: node.totalBytes), 8, right: true))  \(Out.bar(file.bytes, of: node.totalBytes))  \(Out.pad(Format.relative(epoch: file.modified), 10))  \(file.name)")
        }
        let shownFiles = bigFiles.prefix(10).reduce(0) { $0 + $1.bytes }
        let restFiles = node.ownBytes - shownFiles
        if restFiles > 0 {
            Out.line("\(Out.pad(Format.bytes(restFiles), 10, right: true))  \(Out.pad(Format.percent(restFiles, of: node.totalBytes), 8, right: true))  \(Out.pad("", 20))  \(Out.pad("", 10))  （其余 \(node.ownFiles - Int64(min(bigFiles.count, 10))) 个文件）")
        }
        let shown = children.reduce(0) { $0 + $1.totalBytes }
        let hiddenDirs = node.totalBytes - node.ownBytes - shown
        if hiddenDirs > 0 {
            Out.line("\(Out.pad(Format.bytes(hiddenDirs), 10, right: true))  \(Out.pad(Format.percent(hiddenDirs, of: node.totalBytes), 8, right: true))  （其余子目录，--top 可显示更多）")
        }
    }

    // MARK: - sessions

    func sessions() throws {
        let list = try engine.sessions.sessions(root: args.value("--root").map(PathUtil.normalize), limit: args.int("--limit") ?? 30)
        if args.json { return try Out.json(list) }
        Out.line("\(Out.pad("ID", 5))  \(Out.pad("时间", 16))  \(Out.pad("方式", 6))  \(Out.pad("扫描范围大小", 12, right: true))  \(Out.pad("卷可用", 10, right: true))  \(Out.pad("读目录", 9, right: true))  根路径")
        for session in list {
            Out.line("\(Out.pad(String(session.id), 5))  \(Format.dateTime(session.finishedAt))  \(Out.pad(session.mode == "full" ? "全量" : "增量", 6))  \(Out.pad(Format.bytes(session.totalBytes), 12, right: true))  \(Out.pad(Format.bytes(session.volumeFree), 10, right: true))  \(Out.pad(String(session.directoriesRead), 9, right: true))  \(PathUtil.display(session.root))")
        }
    }

    // MARK: - report

    func report() throws {
        let root = try args.value("--root").map(PathUtil.normalize) ?? engine.reports.defaultRoot()
        var from: ScanSession?
        if let id = args.value("--from").flatMap(Int64.init) {
            from = try engine.sessions.session(id: id)
        } else if let days = args.int("--days"), let root {
            from = try engine.sessions.session(root: root, atOrBefore: Date().addingTimeInterval(-Double(days) * 86_400))
        }
        var evaluations: [RuleEvaluation]?
        if args.has("--rules") {
            evaluations = engine.rules.evaluateAll { Out.status("评估规则：\($0)") }
            Out.clearStatus()
        }
        let report = try engine.reports.report(root: root, from: from, evaluations: evaluations)
        if args.json { return try Out.json(report) }

        Out.line("■ \(PathUtil.display(report.root)) 的空间变化")
        if let base = report.from {
            let hint = args.value("--from") == nil && args.value("--days") == nil ? "；默认与上一次扫描对比，--days 7 可与一周前对比" : ""
            Out.line("  \(Format.dateTime(base.finishedAt)) → \(Format.dateTime(report.to.finishedAt))（快照 #\(base.id) → #\(report.to.id)\(hint)）")
            Out.line("  扫描范围：\(Format.bytes(base.totalBytes)) → \(Format.bytes(report.to.totalBytes))（\(Format.delta(report.scannedDelta))）")
            if let volume = report.volumeUsedDelta {
                let outside = volume - report.scannedDelta
                Out.line("  整个卷已用：\(Format.delta(volume))，其中扫描范围之外 \(Format.delta(outside))（系统数据、未扫描目录、APFS 快照等）")
            }
            if !report.cleanupsBetween.isEmpty {
                Out.line("  期间清理 \(report.cleanupsBetween.count) 次，移除 \(Format.bytes(report.cleanedBetweenBytes))：" + report.cleanupsBetween.map { "#\($0.id) \($0.title)" }.joined(separator: "、"))
            }
            Out.line()
            printFindings("增长来自", report.growth)
            printFindings("减少来自", report.shrink)
        } else {
            Out.line("  只有一次快照（#\(report.to.id)，\(Format.dateTime(report.to.finishedAt))），下次扫描后才能对比。")
            Out.line()
        }
        if !report.regrowth.isEmpty {
            Out.line("■ 清理过又长回来的（当前 ≥ 100 MB）")
            for entry in report.regrowth.prefix(12) {
                Out.line("  \(Out.pad(Format.bytes(entry.currentBytes), 9, right: true))  \(PathUtil.display(entry.path))")
                Out.line("             清理过 \(entry.timesCleaned) 次，最近 \(Format.dateTime(entry.lastCleaned))（\(Format.relative(entry.lastCleaned))），记录移除 \(Format.bytes(entry.lastRemovedBytes))；来源 \(entry.sources.joined(separator: "、"))")
                var parts = ["之后新长出 \(Format.bytes(entry.regrownBytes))"]
                if entry.survivedBytes > 0 {
                    parts.append("另有 \(Format.bytes(entry.survivedBytes)) 的最后修改早于那次清理（多半当时没删掉，也可能是解压保留了旧时间戳）")
                }
                Out.line("             " + parts.joined(separator: "；"))
            }
            Out.line()
        }
        Out.line("■ 建议" + (args.has("--rules") ? "" : "（加 --rules 会同时评估全部清理规则）"))
        if report.suggestions.isEmpty { Out.line("  暂无") }
        for (index, suggestion) in report.suggestions.prefix(20).enumerated() {
            let tag: String = switch suggestion.kind {
            case .rule: "规则"
            case .regrowth: "回涨"
            case .uncovered: "未覆盖"
            case .git: "git"
            case .trash: "废纸篓"
            }
            let bytes = suggestion.estimatedBytes > 0 ? "（约 \(Format.bytes(suggestion.estimatedBytes))）" : ""
            Out.line("  \(index + 1). [\(tag)] \(suggestion.title)\(bytes)")
            Out.line("     \(suggestion.detail)")
            if let rule = suggestion.ruleID { Out.line("     → msm rules --id \(rule)") }
            if let operation = suggestion.gitOperation { Out.line("     → msm git preview \(verb(of: operation)) \(PathUtil.display(operation.path))") }
        }
    }

    private func printFindings(_ title: String, _ findings: [GrowthFinding]) {
        guard !findings.isEmpty else { return }
        Out.line("■ \(title)（单项 ≥ \(Format.bytes(engine.config.reportMinDeltaBytes))）")
        for finding in findings.prefix(15) {
            let name = PathUtil.display(finding.path) + (finding.isResidual ? " 下的其他零散变化" : "")
            Out.line("  \(Out.pad(Format.delta(finding.delta), 10, right: true))  \(name)  [\(finding.status.title)\(finding.isResidual ? "" : "，\(Format.bytes(finding.before)) → \(Format.bytes(finding.after))")]")
            if !finding.contributors.isEmpty, !finding.isResidual {
                Out.line("              主要来自：" + finding.contributors.prefix(3).map { "\($0.name)（\(Format.delta($0.delta))）" }.joined(separator: "、"))
            }
            if !finding.ruleTitles.isEmpty {
                Out.line("              规则：" + finding.ruleTitles.prefix(3).joined(separator: "、"))
            }
            for hit in finding.history.sorted(by: { $0.date > $1.date }).prefix(2) {
                let relation = hit.relation == .same ? "" : (hit.relation == .inside ? "（其中 \(PathUtil.display(hit.path))）" : "（上级 \(PathUtil.display(hit.path))）")
                Out.line("              \(Format.dateTime(hit.date)) 清理过\(relation)，移除 \(Format.bytes(hit.removedBytes))\(hit.source == "msm" ? "" : " · \(hit.source)")")
            }
            if let repo = finding.gitRepo { Out.line("              git 仓库：\(PathUtil.display(repo))") }
        }
        Out.line()
    }

    // MARK: - rules

    func rules() throws {
        if args.positional.count > 1, args.positional[1] == "set" {
            return try setRule()
        }
        var evaluations: [RuleEvaluation]
        if let id = args.value("--id") {
            guard let rule = engine.rules.rule(id: id) else { throw MSMError("没有规则 \(id)") }
            evaluations = [engine.rules.evaluate(rule)]
        } else {
            evaluations = engine.rules.evaluateAll(onlyEnabled: !args.has("--all")) { Out.status("评估规则：\($0)") }
            Out.clearStatus()
        }
        if args.json { return try Out.json(evaluations) }
        evaluations.sort { ($0.reclaimableBytes, $0.reclaimableUnknown ? 1 : 0) > ($1.reclaimableBytes, $1.reclaimableUnknown ? 1 : 0) }
        let single = args.value("--id") != nil
        var total: Int64 = 0
        for evaluation in evaluations where single || args.has("--all") || !evaluation.candidates.isEmpty {
            let rule = evaluation.rule
            total += evaluation.reclaimableBytes
            let reclaimable = evaluation.reclaimableUnknown ? "执行后才知道" : Format.bytes(evaluation.reclaimableBytes)
            Out.line("■ \(rule.title)  [\(rule.id) · \(rule.target.kindTitle) · \(rule.risk.title)\(rule.enabled ? "" : " · 已停用")]  可清理 \(reclaimable) / 共 \(Format.bytes(evaluation.totalBytes))")
            switch rule.target {
            case .versioned(let target): Out.line("  策略：\(target.policy.summary)")
            case .aged(let target): Out.line("  策略：\(target.olderThanDays) 天未更新的清理")
            case .command(let command): Out.line("  命令：\(command.commandLine)")
            case .paths: break
            }
            if single { Out.line("  \(rule.summary)\n  代价：\(rule.recovery)") }
            if let note = evaluation.note { Out.line("  · \(note)") }
            let limit = single ? Int.max : 12
            for candidate in evaluation.candidates.prefix(limit) {
                let mark = candidate.decision == .remove ? "✗ 清理" : "✓ 保留"
                let label = candidate.version.map { v in candidate.name == v ? v : "\(candidate.name)" } ?? PathUtil.display(candidate.path)
                Out.line("  \(mark) \(Out.pad(Format.bytes(candidate.bytes), 9, right: true))  \(Out.pad(label, 44))  \(candidate.reasons.joined(separator: "；"))")
            }
            if evaluation.candidates.count > limit { Out.line("  …… 还有 \(evaluation.candidates.count - limit) 项，msm rules --id \(rule.id) 查看全部") }
            Out.line()
        }
        Out.line("合计可清理：\(Format.bytes(total))。执行：msm clean --rule <规则ID> [--dry-run]")
    }

    private func setRule() throws {
        guard args.positional.count > 2 else { throw MSMError("用法：msm rules set <规则ID> keepLatest=3 keepWithinDays=7 …") }
        let id = args.positional[2]
        guard engine.rules.rule(id: id) != nil else { throw MSMError("没有规则 \(id)") }
        var override = engine.config.ruleOverrides[id] ?? RuleOverride()
        for pair in args.positional.dropFirst(3) {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw SnapshotQueryError.invalid("参数格式应为 key=value：\(pair)") }
            let value = parts[1]
            if ["keepReferenced", "enabled"].contains(parts[0]) {
                guard ["true", "false"].contains(value) else { throw SnapshotQueryError.invalid("参数应为布尔值：\(pair)") }
            } else if (Int(value) ?? -1) < 0 {
                throw SnapshotQueryError.invalid("参数应为非负整数：\(pair)")
            }
            switch parts[0] {
            case "keepLatest": override.keepLatest = Int(value)
            case "keepWithinDays": override.keepWithinDays = Int(value)
            case "keepReferenced": override.keepReferenced = value == "true"
            case "olderThanDays": override.olderThanDays = Int(value)
            case "enabled": override.enabled = value == "true"
            default: throw SnapshotQueryError.invalid("未知参数 \(parts[0])")
            }
        }
        try engine.updateConfig { $0.ruleOverrides[id] = override }
        if args.json { return try Out.json(override) }
        Out.line("已更新 \(id)（写入 \(PathUtil.display(engine.paths.config))）")
        let evaluation = engine.rules.evaluate(engine.rules.rule(id: id)!)
        Out.line("现在可清理 \(Format.bytes(evaluation.reclaimableBytes))，保留 \(Format.bytes(evaluation.keptBytes))")
    }

    // MARK: - clean

    func clean() throws {
        let ruleIDs = args.values("--rule")
        let paths = Set(args.values("--path").map(PathUtil.normalize))
        guard !paths.contains(where: ProtectedPaths.permanentLock) else {
            throw MSMError("启动盘和个人目录受永久保护，请指定具体子项")
        }
        guard !ruleIDs.isEmpty || !paths.isEmpty else { throw MSMError("请用 --rule <规则ID> 或 --path <路径> 指定清理内容") }
        var plan: CleanupPlan
        if !ruleIDs.isEmpty {
            let rules = try ruleIDs.map { id -> CleanupRule in
                guard let rule = engine.rules.rule(id: id) else { throw MSMError("没有规则 \(id)") }
                return rule
            }
            let references = engine.rules.buildReferenceIndex(for: rules)
            let evaluations = rules.map { engine.rules.evaluate($0, references: references) }
            plan = engine.rules.plan(from: evaluations, only: paths.isEmpty ? nil : paths)
        } else {
            plan = CleanupPlan(title: "手动清理", items: paths.map { path in
                PlanItem(id: "path:" + path, title: PathUtil.display(path), ruleID: nil, action: .removePath(path),
                         estimatedBytes: engine.sizeOf(path).bytes, risk: .review, reason: "命令行手动指定", alwaysDelete: false)
            })
        }
        let mode: DeletionMode = args.has("--delete") ? .delete : (args.has("--trash") ? .trash : engine.config.deletionMode)
        if args.has("--ai") {
            guard !ruleIDs.isEmpty, !args.has("--delete"), !args.has("--trash"),
                  !plan.items.contains(where: { $0.action.kind == "command" }) else {
                throw MSMError("--ai 仅支持路径类规则，按规则指定的方式处理。请勿同时传入 --delete 或 --trash")
            }
            let source = plan, config = engine.config, dir = engine.paths.aiWorkDirectory
            plan = try waitForAI { try await AICleanup.plan(source, config: config, workDirectory: dir) }
        } else if engine.config.customRules.contains(where: { ruleIDs.contains($0.id) && $0.cleanupInstruction?.isEmpty == false }) {
            throw MSMError("自然语言规则需要 --ai，请先用 --ai --dry-run 核对清单")
        }
        if args.json, args.has("--dry-run") || plan.items.isEmpty { return try Out.json(plan) }
        guard !plan.items.isEmpty else {
            Out.line("没有需要清理的项目。")
            return
        }
        if !args.json || !args.has("--yes") {
            let show = args.json ? Out.error : Out.line
            show("■ 清理计划：\(plan.items.count) 项，预计 \(Format.bytes(plan.estimatedBytes))，方式：\(args.has("--ai") ? "按规则" : mode.title)")
            for item in plan.items {
                show("  \(Out.pad(Format.bytes(item.estimatedBytes), 9, right: true))  [\(item.risk.title)] \(item.title)")
                show("             \(item.mode(fallback: mode).title) · \(item.reason)")
                if case .removeChildren(_, let paths) = item.action {
                    for path in paths { show("             " + PathUtil.display(path)) }
                }
            }
            if !args.has("--ai"), mode == .trash, plan.items.contains(where: { !$0.alwaysDelete }) {
                show("  注意：移入废纸篓不会立即释放空间，清空废纸篓后才释放；加 --delete 直接删除。")
            }
        }
        if args.has("--dry-run") { return }
        for item in plan.items {
            if let lock = engine.config.overlappingProtection(item.action.primaryPath), case .removePath = item.action {
                throw MSMError("清理范围涉及受保护的项目 " + PathUtil.display(lock))
            }
        }
        guard Out.confirm("确认执行？", assumeYes: args.has("--yes")) else {
            if args.json { return try Out.json(["cancelled": true]) }
            Out.line("已取消。")
            return
        }
        if !ruleIDs.isEmpty, !engine.rules.isCurrent(plan) {
            throw MSMError("规则或候选已变化，请重新核对")
        }
        let result = try engine.cleaner.execute(plan, mode: mode) { progress in
            Out.status("[\(progress.index + 1)/\(progress.total)] \(progress.phase)：\(progress.title)")
        }
        Out.clearStatus()
        if args.json { return try Out.json(result) }
        printRunResult(result.run, items: result.items)
        Out.line("  清单：\(PathUtil.display(result.manifestPath))")
        if let session = result.sessionAfter { Out.line("  清理后快照：#\(session.id)（msm history \(result.run.id) 查看前后对照）") }
    }

    private func printRunResult(_ run: CleanupRunRecord, items: [CleanupItemRecord]) {
        Out.line("■ 清理记录 #\(run.id) \(run.title)  \(Format.dateTime(run.startedAt))  来源 \(run.source)  方式 \(run.deletionMode)")
        Out.line("  成功 \(run.succeeded) · 失败 \(run.failed) · 跳过 \(run.skipped)；目标路径清理前 \(Format.bytes(run.measuredBefore)) → 清理后 \(Format.bytes(run.measuredAfter))，移除 \(Format.bytes(run.removedBytes))")
        if run.isRunning {
            Out.line("  进行中：结束后才会写入清理前后的实测大小和卷可用空间变化")
        } else if run.volumeFreeBefore > 0 {
            Out.line("  卷可用空间：\(Format.bytes(run.volumeFreeBefore)) → \(Format.bytes(run.volumeFreeAfter))（\(Format.delta(run.volumeGain))）")
        }
        for item in items {
            let sizes = "\(Format.bytes(item.bytesBefore)) → \(Format.bytes(item.bytesAfter))"
            Out.line("  [\(item.status.title)] \(Out.pad(sizes, 22))  \(PathUtil.display(item.path))\(item.message.map { "  · \($0)" } ?? "")")
        }
    }

    // MARK: - history

    func historyList() throws {
        let runs = try engine.cleanups.runs(limit: args.int("--limit") ?? 50)
        if args.json { return try Out.json(runs) }
        let total = runs.reduce(0) { $0 + $1.removedBytes }
        Out.line("共 \(runs.count) 次清理，累计移除 \(Format.bytes(total))")
        for run in runs {
            let gain = run.isRunning ? "进行中" : (run.volumeFreeBefore > 0 ? "卷 \(Format.delta(run.volumeGain))" : "")
            Out.line("  #\(Out.pad(String(run.id), 4)) \(Format.dateTime(run.startedAt))  \(Out.pad(run.source, 12))  \(Out.pad(Format.bytes(run.removedBytes), 9, right: true))  \(Out.pad(gain, 14))  \(run.succeeded)/\(run.failed)/\(run.skipped)  \(run.title)")
        }
    }

    // MARK: - ai

    func ai() throws {
        defer { engine.shutdownAI() }
        if args.has("--list") {
            let results = engine.ai.store.all()
            if args.json { return try Out.json(results) }
            guard !results.isEmpty else {
                Out.line("还没有 AI 分析结果。")
                return
            }
            for result in results {
                Out.line("\(Out.pad(result.reply.verdict.title, 8))  \(Out.pad(Format.bytes(result.bytesAtAnalysis), 9, right: true))  \(Format.dateTime(result.analyzedAt))  \(PathUtil.display(result.path))")
                if !result.reply.summary.isEmpty { Out.line("          \(result.reply.summary)") }
            }
            return
        }

        guard let target else { throw MSMError("用法：msm ai <路径> [--prompt] [--json]，或用 msm ai --list 查看已保存的结果") }
        let path = PathUtil.normalize(target)
        let inventory = engine.git.cachedInventory()
        if args.has("--prompt") {
            let prompt = try engine.ai.prompt(for: path, inventory: inventory)
            if args.json { return try Out.json(["prompt": prompt]) }
            Out.line(prompt)
            return
        }

        Out.status("AI 分析 \(PathUtil.display(path))…")
        let result = try waitForAI {
            try await engine.ai.analyze(path: path, inventory: inventory)
        }
        Out.clearStatus()
        if args.json { return try Out.json(result) }

        let reply = result.reply
        Out.line("■ \(reply.verdict.title) · \(PathUtil.display(result.path))")
        if !reply.summary.isEmpty { Out.line("  一句话：\(reply.summary)") }
        if !reply.category.isEmpty { Out.line("  是什么：\(reply.category)") }
        if !reply.source.isEmpty { Out.line("  从哪来：\(reply.source)") }
        if !reply.impact.isEmpty { Out.line("  删除影响：\(reply.impact)") }
        if !reply.reasons.isEmpty {
            Out.line("  依据：")
            for (index, reason) in reply.reasons.enumerated() {
                Out.line("    \(index + 1). \(reason)")
            }
        }
        Out.line("  后端：\(result.backend) · 用时 \(Format.duration(result.durationSeconds)) · 分析于 \(Format.dateTime(result.analyzedAt))")
    }

    /// CLI 是同步的：把 async 调用放到后台任务，用信号量等结果。
    private func waitForAI<T>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let semaphore = DispatchSemaphore(value: 0)
        let box = Locked<Result<T, Error>?>(nil)
        Task.detached {
            do {
                let value = try await operation()
                box.withValue { $0 = .success(value) }
            } catch {
                box.withValue { $0 = .failure(error) }
            }
            semaphore.signal()
        }
        semaphore.wait()
        guard let result = box.withValue({ $0 }) else { throw MSMError("AI 调用没有返回结果") }
        return try result.get()
    }

    // MARK: - git

    func git() throws {
        let sub = target
        if sub == "preview" || sub == "run" {
            return try gitAction(execute: sub == "run")
        }
        let service = engine.git
        var inventory = service.cachedInventory()
        if args.has("--refresh") || inventory == nil {
            inventory = service.refresh { Out.status("盘点 git 仓库：\($0)") }
            Out.clearStatus()
        }
        guard let inventory else { return }
        if args.json { return try Out.json(inventory) }
        Out.line("■ git 资产：\(inventory.groups.count) 个远端 · \(inventory.cloneCount) 个 clone · \(inventory.worktreeCount) 个工作区 · 共 \(Format.bytes(inventory.totalBytes))")
        Out.line("  盘点于 \(Format.relative(inventory.generatedAt))（用时 \(Format.duration(inventory.durationSeconds))），--refresh 重新盘点；仓库来源于扫描缓存，先 msm scan ~ 才能发现全部仓库")
        Out.line()
        let groups = args.has("--all") ? inventory.groups : Array(inventory.groups.prefix(15))
        for group in groups {
            Out.line("● \(group.displayURL)")
            Out.line("  共 \(Format.bytes(group.totalBytes)) · \(group.clones.count) 个 clone · \(group.worktreeCount) 个工作区 · 最近活动 \(Format.relative(epoch: group.lastActivity))")
            for clone in group.clones {
                var traits: [String] = []
                if clone.shallow { traits.append("shallow") }
                if let filter = clone.partialFilter { traits.append(filter) }
                if clone.lfsBytes > 0 { traits.append("LFS \(Format.bytes(clone.lfsBytes))") }
                if clone.garbageBytes > 0 { traits.append("垃圾 \(Format.bytes(clone.garbageBytes))") }
                let unpushed = clone.unpushedCommits.map { $0 == 0 ? "无未推送" : "未推送 \($0) 个提交" } ?? "未推送未知"
                Out.line("  └ clone \(PathUtil.display(clone.mainWorktree ?? clone.commonDir))  .git \(Format.bytes(clone.gitDirBytes))\(traits.isEmpty ? "" : "（\(traits.joined(separator: " · "))）") · \(unpushed)\(clone.stashCount > 0 ? " · stash \(clone.stashCount)" : "")")
                for (index, worktree) in clone.worktrees.enumerated() {
                    let branch = worktree.branch ?? (worktree.detached ? "(detached \(worktree.head?.prefix(8) ?? ""))" : "-")
                    let prefix = index == clone.worktrees.count - 1 ? "└" : "├"
                    let size = worktree.exists ? Format.bytes(worktree.bytes) : "登记 \(Format.bytes(worktree.adminBytes))"
                    var state = worktree.state.title
                    if worktree.state == .untrackedOnly { state = "未跟踪 \(worktree.untrackedCount)" }
                    if worktree.state == .dirty { state = "修改 \(worktree.modifiedCount)" }
                    Out.line("     \(prefix) \(worktree.isMain ? "[主] " : "")\(Out.pad(PathUtil.display(worktree.path), 58)) \(Out.pad(String(branch.suffix(36)), 36)) \(Out.pad(size, 10, right: true))  \(Out.pad(state, 12))  \(Format.relative(epoch: worktree.lastActivity))")
                }
                if !clone.prunableWorktrees.isEmpty {
                    Out.line("     → msm git preview prune \(PathUtil.display(clone.mainWorktree ?? clone.commonDir))")
                }
            }
            Out.line()
        }
        if groups.count < inventory.groups.count { Out.line("…… 还有 \(inventory.groups.count - groups.count) 个远端，--all 显示全部") }
    }

    private func verb(of operation: GitOperation) -> String {
        switch operation {
        case .pruneWorktrees: "prune"
        case .removeWorktree: "remove"
        case .deleteClone: "delete"
        case .slimClone: "slim"
        }
    }

    private func gitAction(execute: Bool) throws {
        guard args.positional.count > 3 else { throw MSMError("用法：msm git \(execute ? "run" : "preview") <prune|remove|delete|slim> <路径>") }
        let verb = args.positional[2]
        let path = PathUtil.normalize(args.positional[3])
        guard let commonDir = resolveCommonDir(path) else { throw MSMError("\(PathUtil.display(path)) 不是 git 工作区或 .git 目录") }
        let operation: GitOperation
        switch verb {
        case "prune": operation = .pruneWorktrees(commonDir: commonDir)
        case "remove": operation = .removeWorktree(commonDir: commonDir, worktree: path)
        case "delete": operation = .deleteClone(commonDir: commonDir, worktree: path)
        case "slim": operation = .slimClone(commonDir: commonDir, worktree: path)
        default: throw MSMError("未知操作 \(verb)，可选 prune / remove / delete / slim")
        }
        Out.status("检查仓库最新状态……")
        let actions = GitActions(engine: engine)
        let preview = actions.preview(operation)
        Out.clearStatus()
        if args.json, !execute { return try Out.json(preview) }

        if !args.json || !args.has("--yes") {
            let show = args.json ? Out.error : Out.line
            show("■ \(preview.title)：\(PathUtil.display(preview.target))")
            show("  预计回收：\(Format.bytes(preview.estimatedBytes))")
            for blocker in preview.blockers { show("  ✗ \(blocker)") }
            for warning in preview.warnings { show("  ! \(warning)") }
            show("  步骤：")
            for (index, step) in preview.steps.enumerated() { show("    \(index + 1). \(step)") }
            if !preview.backup.isEmpty {
                show("  未跟踪 / 被忽略的内容：")
                for entry in preview.backup.prefix(25) {
                    show("    \(entry.included ? "备份" : "丢弃") \(Out.pad(Format.bytes(entry.bytes), 9, right: true))  \(Out.pad(entry.path, 48))  \(entry.reason)")
                }
                if preview.backup.count > 25 { show("    …… 共 \(preview.backup.count) 项") }
            }
        }
        guard execute else { return }
        guard preview.canExecute else { throw MSMError("存在阻塞项，未执行") }
        let mode: DeletionMode = args.has("--delete") ? .delete : (args.has("--trash") ? .trash : engine.config.deletionMode)
        guard Out.confirm("确认执行「\(preview.title)」（方式：\(mode.title)）？", assumeYes: args.has("--yes")) else {
            if args.json { return try Out.json(["cancelled": true]) }
            Out.line("已取消。")
            return
        }
        let plan = CleanupPlan(title: preview.title, items: [PlanItem(
            id: "git:" + operation.kind + ":" + operation.path, title: preview.title + " " + PathUtil.display(operation.path), ruleID: nil,
            action: .git(operation), estimatedBytes: preview.estimatedBytes, risk: .review, reason: preview.steps.joined(separator: "；"), alwaysDelete: false
        )])
        let result = try engine.cleaner.execute(plan, mode: mode) { Out.status("\($0.phase)：\($0.title)") }
        Out.clearStatus()
        defer { _ = engine.git.refresh() }
        if args.json { return try Out.json(result) }
        printRunResult(result.run, items: result.items)
        if let detail = result.items.first?.detail { Out.line("  详情：\(detail)") }
    }

    private func resolveCommonDir(_ path: String) -> String? {
        if FileStat.exists(path + "/HEAD"), FileStat.exists(path + "/objects") { return path }
        if FileStat.lstat(path + "/.git")?.isDirectory == true { return path + "/.git" }
        if let pointer = GitFilesBridge.pointer(path), let range = pointer.range(of: "/worktrees/", options: .backwards) {
            return String(pointer[..<range.lowerBound])
        }
        // 目录已不存在的 worktree：在已知 clone 的登记里找。
        for clone in engine.git.cachedInventory()?.allClones ?? [] where clone.worktrees.contains(where: { $0.path == path }) {
            return clone.commonDir
        }
        return nil
    }
}

enum GitFilesBridge {
    static func pointer(_ worktree: String) -> String? {
        guard let text = try? String(contentsOfFile: worktree + "/.git", encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("gitdir:") {
            let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            return raw.hasPrefix("/") ? PathUtil.normalize(raw) : PathUtil.normalize(worktree + "/" + raw)
        }
        return nil
    }
}
