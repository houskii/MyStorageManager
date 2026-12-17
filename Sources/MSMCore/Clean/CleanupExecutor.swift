import Foundation

public struct CleanupProgress: Sendable {
    public var index: Int
    public var total: Int
    public var title: String
    public var phase: String
    /// 删除进度：文件 + 目录的条目数；分母取自扫描缓存，缓存里没有时为 0。
    public var filesDone: Int64 = 0
    public var filesTotal: Int64 = 0
    /// 整个计划已释放 / 预计释放的字节数，按当前项的文件进度折算。
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64 = 0
    /// 当前文件夹和清理方式，状态区第二行用。
    public var itemPath: String?
    public var itemMode: String?

    public init(
        index: Int, total: Int, title: String, phase: String, filesDone: Int64 = 0, filesTotal: Int64 = 0,
        bytesDone: Int64 = 0, bytesTotal: Int64 = 0, itemPath: String? = nil, itemMode: String? = nil
    ) {
        self.index = index
        self.total = total
        self.title = title
        self.phase = phase
        self.filesDone = filesDone
        self.filesTotal = filesTotal
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.itemPath = itemPath
        self.itemMode = itemMode
    }
}

public struct CleanupResult: Codable, Sendable {
    public var run: CleanupRunRecord
    public var items: [CleanupItemRecord]
    public var manifestPath: String
    /// 清理后快照：直接从删除结果更新后的缓存生成，不再扫描。
    public var sessionAfter: ScanSession?
    /// 因为没删干净而做过全量重读的路径。正常情况下为空，用来确认清理过程没有扫描。
    public var rescannedPaths: [String] = []
}

/// 执行清理计划。每一项都记录清理前后的实测大小，整次运行记录卷可用空间变化。
/// 删除直接更新缓存（目录删子树、文件扣父目录），结束后从缓存生成“清理后”快照；
/// 只有没删干净的路径、命令类测量路径和 git 操作目标才做一次全量重读。
public struct CleanupExecutor {
    let engine: Engine

    init(engine: Engine) { self.engine = engine }

    public func execute(
        _ plan: CleanupPlan,
        mode overrideMode: DeletionMode? = nil,
        rescanAfter: Bool = true,
        progress: ((CleanupProgress) -> Void)? = nil
    ) throws -> CleanupResult {
        let fallback = overrideMode ?? engine.config.deletionMode
        let mode = plan.items.first.map { $0.mode(fallback: fallback) } ?? fallback
        if plan.items.contains(where: { $0.aiFingerprint != nil }),
           !AICleanup.isUnchanged(plan) || !engine.rules.isCurrent(plan) {
            throw MSMError("AI 筛选后文件或规则已变化，请重新生成清单")
        }
        let config = engine.config
        let protected = ProtectedPaths(config: config)
        // 即使来自 CLI 或旧的预览，也不允许把自然语言条件降级为整目录删除。
        for item in plan.items {
            guard let rule = config.customRules.first(where: { $0.id == item.ruleID }),
                  rule.cleanupInstruction?.isEmpty == false else { continue }
            guard engine.rules.isCurrent(CleanupPlan(title: plan.title, items: [item])) else {
                throw MSMError("请先在清理候选中按 AI 规则生成明细")
            }
        }
        let volumeBefore = VolumeInfo.of(PathUtil.home).free
        let roots = (try? engine.cache.roots()) ?? []
        let affectedRoot = roots
            .filter { root in plan.items.contains { PathUtil.isSameOrAncestor(root.path, of: $0.action.primaryPath) } }
            .min { $0.path.count < $1.path.count }
        let sessionBefore = affectedRoot.flatMap { try? engine.sessions.latest(root: $0.path) }?.id
        let gitRoots = ((try? engine.cache.flaggedNodes(.gitRoot)) ?? []).map(\.path)

        let runID = try engine.cleanups.beginRun(title: plan.title, mode: mode, volumeFree: volumeBefore, estimated: plan.estimatedBytes, sessionBefore: sessionBefore)
        var records: [CleanupItemRecord] = []
        var rescannedPaths: [String] = []
        let bytesTotal = max(0, plan.estimatedBytes)
        var completedBytes: Int64 = 0
        for (index, item) in plan.items.enumerated() {
            let mode = item.mode(fallback: fallback)
            let entries = expectedEntries(for: item.action)
            let baseBytes = completedBytes
            let actualBytes = expectedBytes(for: item.action)
            let itemEstimate = actualBytes > 0 ? actualBytes : max(0, item.estimatedBytes)
            let itemPath = item.action.primaryPath
            let itemMode: String
            if case .removeChildren = item.action {
                itemMode = "只清旧的"
            } else if case .command = item.action {
                itemMode = "官方命令"
            } else if case .git = item.action {
                itemMode = "仓库操作"
            } else {
                itemMode = "整个文件夹"
            }
            /// 当前项内部按条目进度折算字节；调用可能来自并行删除的多个线程，只读取不变量。
            let report: (Int64, String) -> Void = { done, phase in
                let clamped = min(max(0, done), entries)
                let fraction = entries > 0 ? Double(clamped) / Double(entries) : 0
                let bytes = min(bytesTotal, baseBytes + Int64(Double(itemEstimate) * fraction))
                progress?(CleanupProgress(
                    index: index, total: plan.items.count, title: item.title, phase: phase,
                    filesDone: clamped, filesTotal: entries, bytesDone: bytes, bytesTotal: bytesTotal,
                    itemPath: itemPath, itemMode: itemMode
                ))
            }
            report(0, "清理")
            var record = CleanupItemRecord(
                run: runID, seq: index, path: item.action.primaryPath, ruleID: item.ruleID, kind: item.action.kind,
                action: (item.alwaysDelete ? DeletionMode.delete : mode).rawValue, bytesBefore: 0, bytesAfter: 0,
                status: .skipped, message: nil, detail: nil
            )
            switch item.action {
            case .removePath(let path):
                let outcome = removePath(path, item: item, mode: mode, protected: protected, gitRoots: gitRoots) { done in
                    report(done, "删除")
                }
                record = outcome.record
                rescannedPaths += outcome.rescanned
            case .removeChildren(let parent, let children):
                let outcome = removeChildren(parent: parent, children: children, item: item, mode: mode, protected: protected, gitRoots: gitRoots) { done in
                    report(done, "删除")
                }
                record = outcome.record
                rescannedPaths += outcome.rescanned
            case .command(let command):
                let targets = command.measurePaths.flatMap { PathUtil.expandGlob($0) }
                if let path = targets.first(where: { config.overlappingProtection($0) != nil }) {
                    record.message = "命令涉及受保护的路径 " + PathUtil.display(path)
                    break
                }
                runCommand(command, record: &record)
                for path in command.measurePaths.flatMap({ PathUtil.expandGlob($0) }) where rescanIfDirectory(path) {
                    rescannedPaths.append(path)
                }
            case .git(let operation):
                if let path = config.overlappingProtection(operation.path) {
                    record.message = "仓库操作涉及受保护的路径 " + PathUtil.display(path)
                    break
                }
                let outcome = GitActions(engine: engine).execute(operation, mode: mode) { phase in
                    report(0, phase)
                }
                record.type = "dir"
                record.action = outcome.action
                record.bytesBefore = outcome.bytesBefore
                record.bytesAfter = outcome.bytesAfter
                record.status = outcome.status
                record.message = outcome.message
                record.detail = outcome.detail
                if FileStat.exists(operation.path) {
                    if rescanIfDirectory(operation.path) { rescannedPaths.append(operation.path) }
                } else if let id = try? engine.cache.nodeID(for: operation.path) {
                    try? engine.cache.removeSubtree(id: id)
                }
            }
            record.run = runID
            record.seq = index
            try engine.cleanups.addItem(record)
            records.append(record)
            completedBytes += record.bytesBefore
        }

        var sessionAfter: ScanSession?
        if rescanAfter, let root = affectedRoot, (try? engine.sessions.pendingCalibration(root: root.path)) == nil {
            progress?(CleanupProgress(
                index: plan.items.count, total: plan.items.count, title: "更新缓存", phase: "更新缓存",
                filesDone: 0, filesTotal: 0, bytesDone: min(completedBytes, bytesTotal), bytesTotal: bytesTotal
            ))
            let started = Date()
            // 沿用清理前实际建立的索引范围。用户可能刚改过设置，尚未重扫。
            var options = ScanOptions()
            if let sessionBefore, let coverage = try? engine.sessions.coverage(of: sessionBefore) {
                options.fullIndexPaths = Set(coverage.fullIndexPaths)
                options.bigFileThreshold = coverage.fileMinBytes
            }
            sessionAfter = try? engine.sessions.record(
                root: root.path, nodeID: root.node, cache: engine.cache, startedAt: started, mode: .incremental,
                directoriesRead: 0, note: "清理后快照（直接用删除结果更新缓存）", minBytes: engine.config.snapshotMinBytes,
                options: options, volumeUUID: root.fseventsUUID
            )
        }
        let volumeAfter = VolumeInfo.of(PathUtil.home).free
        try engine.cleanups.finishRun(
            id: runID,
            volumeFree: volumeAfter,
            measuredBefore: records.reduce(0) { $0 + $1.bytesBefore },
            measuredAfter: records.reduce(0) { $0 + $1.bytesAfter },
            succeeded: records.filter { $0.status == .succeeded }.count,
            failed: records.filter { $0.status == .failed }.count,
            skipped: records.filter { $0.status == .skipped }.count,
            sessionAfter: sessionAfter?.id
        )
        guard let run = try engine.cleanups.run(id: runID) else { throw MSMError("清理记录丢失") }
        let manifestPath = engine.paths.runManifests + "/run-\(runID).json"
        try writeManifest(path: manifestPath, run: run, plan: plan, items: records)
        return CleanupResult(run: run, items: records, manifestPath: manifestPath, sessionAfter: sessionAfter, rescannedPaths: Array(Set(rescannedPaths)).sorted())
    }

    /// 预计要删除的条目数：目录取缓存里的文件 + 目录 + 自身，单个文件算 1。
    private func expectedEntries(for action: PlanAction) -> Int64 {
        switch action {
        case .removePath(let path):
            if let node = try? engine.cache.node(path: path) {
                return node.totalFiles + node.totalDirs + 1
            }
            if FileStat.lstat(path)?.isDirectory == true { return 0 }
            return FileStat.exists(path) ? 1 : 0
        case .removeChildren(_, let children):
            return children.reduce(0) { $0 + expectedEntries(for: .removePath($1)) }
        case .command, .git:
            return 0
        }
    }

    /// 当前项删除前的实际字节数，用来折算“已释放 X / Y”的当前项进度。
    private func expectedBytes(for action: PlanAction) -> Int64 {
        switch action {
        case .removePath(let path):
            return FileStat.exists(path) ? engine.sizeOf(path, maxCacheAge: 1800).bytes : 0
        case .removeChildren(_, let children):
            return children.reduce(0) { $0 + (FileStat.exists($1) ? engine.sizeOf($1, maxCacheAge: 1800).bytes : 0) }
        case .command, .git:
            return 0
        }
    }

    /// 没删干净、或命令 / git 操作改过的目录：只对这一个路径做全量子树重读。
    private func rescanIfDirectory(_ raw: String) -> Bool {
        let path = PathUtil.normalize(raw)
        guard FileStat.lstat(path)?.isDirectory == true else { return false }
        _ = try? engine.scanner.scan(path: path, forceFull: true, recordSession: false)
        return true
    }

    private func removePath(
        _ raw: String, item: PlanItem, mode: DeletionMode, protected: ProtectedPaths, gitRoots: [String],
        fileProgress: @escaping (Int64) -> Void
    ) -> (record: CleanupItemRecord, rescanned: [String]) {
        let path = PathUtil.normalize(raw)
        var record = CleanupItemRecord(
            run: 0, seq: 0, path: path, ruleID: item.ruleID, kind: item.action.kind,
            action: (item.alwaysDelete ? DeletionMode.delete : mode).rawValue, bytesBefore: 0, bytesAfter: 0,
            status: .skipped, message: nil, detail: nil
        )
        record.type = FileStat.lstat(path).map { $0.isDirectory && !$0.isSymlink ? "dir" : "file" }
        if let hit = protected.protectingPath(for: path) {
            record.message = "受保护：\(PathUtil.display(hit))"
            return (record, [])
        }
        guard FileStat.exists(path) else {
            record.message = "路径不存在"
            return (record, [])
        }
        let key = path.lowercased()
        if let repo = gitRoots.first(where: { PathUtil.isSameOrAncestor(key, of: $0.lowercased()) }) ?? (FileStat.exists(path + "/.git") ? path : nil) {
            record.message = "包含 git 仓库 \(PathUtil.display(repo))，请在 Git 页面按仓库处理"
            return (record, [])
        }
        let info = FileStat.lstat(path)
        let wasDirectory = info?.isDirectory == true && info?.isSymlink == false
        record.bytesBefore = engine.sizeOf(path, maxCacheAge: 1800).bytes
        do {
            if mode == .trash, !item.alwaysDelete {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            } else {
                try Remover.remove(path) { done in fileProgress(done) }
            }
            record.status = .succeeded
        } catch {
            record.status = .failed
            record.message = error.localizedDescription
        }
        var rescanned: [String] = []
        if let remaining = FileStat.lstat(path) {
            record.bytesAfter = engine.sizeOf(path, preferCache: false).bytes
            var isEmptyDirectory = false
            if remaining.isDirectory, !remaining.isSymlink {
                var hasEntries = false
                DirectoryReader().read(path) { _ in hasEntries = true }
                isEmptyDirectory = !hasEntries
            }
            if isEmptyDirectory {
                // 内容已全部删掉，只是目录本身没权限删（例如系统建的 /var/folders/.../X）：算成功，目录保留。
                record.status = .succeeded
                record.message = "内容已清空；目录本身没有删除权限，保留"
            } else if record.status == .succeeded {
                record.status = .failed
                record.message = "删除后路径仍存在"
            }
            // 没删干净：只重读这一个路径，不走 FSEvents。
            if rescanIfDirectory(path) { rescanned = [path] }
        } else if wasDirectory {
            if let id = try? engine.cache.nodeID(for: path) { try? engine.cache.removeSubtree(id: id) }
        } else {
            try? engine.cache.removeFile(path: path, bytes: record.bytesBefore)
        }
        return (record, rescanned)
    }

    /// 只清文件夹里的旧项：每个 child 单独做保护名单 / git / 存在性检查，可删的并行删除。
    /// 整个文件夹只写一条记录，bytesBefore/After 是 children 的合计。
    private func removeChildren(
        parent rawParent: String, children rawChildren: [String], item: PlanItem, mode: DeletionMode,
        protected: ProtectedPaths, gitRoots: [String], fileProgress: @escaping (Int64) -> Void
    ) -> (record: CleanupItemRecord, rescanned: [String]) {
        let parent = PathUtil.normalize(rawParent)
        var record = CleanupItemRecord(
            run: 0, seq: 0, path: parent, ruleID: item.ruleID, kind: item.action.kind,
            action: (item.alwaysDelete ? DeletionMode.delete : mode).rawValue, bytesBefore: 0, bytesAfter: 0,
            status: .skipped, message: nil, detail: nil
        )
        record.type = "dir"
        let children = Array(Set(rawChildren.map(PathUtil.normalize))).sorted()
        guard !children.isEmpty else {
            record.message = "没有要清理的子项"
            return (record, [])
        }

        var skippedReasons: [String] = []
        var deletable: [String] = []
        var beforeBytes: [String: Int64] = [:]
        for child in children {
            let key = child.lowercased()
            guard FileStat.exists(child) else {
                skippedReasons.append("\(PathUtil.display(child)) 不存在")
                continue
            }
            beforeBytes[child] = engine.sizeOf(child, maxCacheAge: 1800).bytes
            record.bytesBefore += beforeBytes[child] ?? 0
            if let hit = protected.protectingPath(for: child) {
                skippedReasons.append("\(PathUtil.display(child)) 受保护（\(PathUtil.display(hit))）")
                continue
            }
            if let repo = gitRoots.first(where: { PathUtil.isSameOrAncestor(key, of: $0.lowercased()) }) ?? (FileStat.exists(child + "/.git") ? child : nil) {
                skippedReasons.append("\(PathUtil.display(child)) 包含 git 仓库 \(PathUtil.display(repo))")
                continue
            }
            deletable.append(child)
        }

        // 预先在当前线程取好每项的条目数和类型：并行阶段只删文件，不碰数据库。
        let entriesPerChild = Dictionary(uniqueKeysWithValues: deletable.map { ($0, expectedEntries(for: .removePath($0))) })
        let wasDirectory = Dictionary(uniqueKeysWithValues: deletable.map { child -> (String, Bool) in
            let info = FileStat.lstat(child)
            return (child, info?.isDirectory == true && info?.isSymlink == false)
        })
        let totalEntries = children.reduce(0) { $0 + expectedEntries(for: .removePath($1)) }
        // 和整个删除一致：选了移入废纸篓就逐项移入废纸篓（可恢复），只有直接删除才真正删掉。
        let useTrash = mode == .trash && !item.alwaysDelete
        let perChild = Locked<[String: Int64]>([:])
        var failures: [String] = []
        var deleted: [String] = []
        let deletedPaths = Locked<[String]>([])
        let failureMessages = Locked<[String]>([])
        func report(_ child: String, _ done: Int64) {
            perChild.withValue { $0[child] = done }
            fileProgress(min(totalEntries, perChild.withValue { $0.values.reduce(0, +) }))
        }
        DispatchQueue.concurrentPerform(iterations: deletable.count) { index in
            let child = deletable[index]
            do {
                if useTrash {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: child), resultingItemURL: nil)
                    report(child, entriesPerChild[child] ?? 1)
                } else {
                    try Remover.remove(child) { done in report(child, done) }
                }
                deletedPaths.withValue { $0.append(child) }
            } catch {
                failureMessages.withValue { $0.append("\(PathUtil.display(child))：\(error.localizedDescription)") }
            }
        }
        deleted = deletedPaths.withValue { $0 }
        failures = failureMessages.withValue { $0 }
        // 删完之后再串行更新缓存：同一个文件夹里的兄弟项并行扣减父目录大小，读写会交错。
        for child in deleted.sorted() where !FileStat.exists(child) {
            if wasDirectory[child] == true {
                if let id = try? engine.cache.nodeID(for: child) { try? engine.cache.removeSubtree(id: id) }
            } else {
                try? engine.cache.removeFile(path: child, bytes: beforeBytes[child] ?? 0)
            }
        }

        // children 删除后的合计；没删干净的在重读前先算实际大小。
        record.bytesAfter = children.reduce(0) { sum, child in
            guard FileStat.exists(child) else { return sum }
            return sum + engine.sizeOf(child, preferCache: false).bytes
        }
        var rescanned: [String] = []
        for child in children where FileStat.exists(child) {
            if rescanIfDirectory(child) { rescanned.append(child) }
        }

        let skippedCount = skippedReasons.count + failures.count
        if skippedCount > 0 {
            let reasons = (skippedReasons + failures).prefix(6).joined(separator: "；")
            record.message = "删除 \(deleted.count) 项，跳过 \(skippedCount) 项：\(reasons)\(skippedCount > 6 ? " 等" : "")"
        } else {
            record.message = "删除 \(deleted.count) 项"
        }
        if !failures.isEmpty {
            record.status = .failed
        } else if !deleted.isEmpty {
            record.status = .succeeded
        } else {
            record.status = .skipped
        }
        return (record, rescanned)
    }

    private func runCommand(_ command: CommandTarget, record: inout CleanupItemRecord) {
        let paths = command.measurePaths.flatMap { PathUtil.expandGlob($0) }
        record.bytesBefore = paths.reduce(0) { $0 + engine.sizeOf($1, preferCache: false).bytes }
        guard Shell.which(command.executable) != nil else {
            record.message = "未找到 \(command.executable)"
            return
        }
        let result = Shell.run(command.executable, command.arguments, timeout: 1800)
        record.bytesAfter = paths.reduce(0) { $0 + engine.sizeOf($1, preferCache: false).bytes }
        record.status = result.succeeded ? .succeeded : .failed
        let output = (result.output + "\n" + result.errorOutput).trimmingCharacters(in: .whitespacesAndNewlines)
        record.detail = String(output.suffix(4000))
        if !result.succeeded {
            record.message = result.timedOut ? "命令超时" : "退出码 \(result.status)"
        }
    }

    private func writeManifest(path: String, run: CleanupRunRecord, plan: CleanupPlan, items: [CleanupItemRecord]) throws {
        struct Manifest: Codable {
            var run: CleanupRunRecord
            var plan: CleanupPlan
            var items: [CleanupItemRecord]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(Manifest(run: run, plan: plan, items: items)).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// 直接删除：用系统的 removefile 逐个删，每删一个条目回报一次进度；顶层子项并行删除。
/// 本机安全扩展会拦截每次文件操作，删除受内核态耗时限制，并行比单线程快得多。
enum Remover {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int64 = 0
        private var lastReport = Date.distantPast
        let report: (Int64) -> Void

        init(report: @escaping (Int64) -> Void) { self.report = report }

        func increment() {
            lock.lock()
            count += 1
            let now = Date()
            let shouldReport = now.timeIntervalSince(lastReport) >= 0.3
            if shouldReport { lastReport = now }
            let value = count
            lock.unlock()
            if shouldReport { report(value) }
        }

        var value: Int64 {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    static func remove(_ path: String, progress: @escaping (Int64) -> Void) throws {
        guard let info = FileStat.lstat(path) else { return }
        let counter = Counter(report: progress)
        guard info.isDirectory, !info.isSymlink else {
            if unlink(path) != 0 { throw MSMError("删除失败：\(String(cString: strerror(errno)))") }
            counter.increment()
            progress(counter.value)
            return
        }
        var children: [String] = []
        DirectoryReader().read(path) { children.append(PathUtil.join(path, $0.name)) }
        let failures = Locked<[String]>([])
        DispatchQueue.concurrentPerform(iterations: children.count) { index in
            if let error = removeTree(children[index], counter: counter) {
                failures.withValue { $0.append(error) }
            }
        }
        if let error = removeTree(path, counter: counter) {
            failures.withValue { $0.append(error) }
        }
        progress(counter.value)
        if let first = failures.withValue({ $0.first }) { throw MSMError(first) }
    }

    /// 后序删除整棵树：文件 unlink，子目录递归，最后 rmdir。返回第一个错误；成功返回 nil。
    private static func removeTree(_ path: String, counter: Counter) -> String? {
        guard let info = FileStat.lstat(path) else { return nil }
        guard info.isDirectory, !info.isSymlink else {
            if unlink(path) != 0, errno != ENOENT { return failure(path) }
            counter.increment()
            return nil
        }
        var entries: [(path: String, isDirectory: Bool)] = []
        let reader = DirectoryReader()
        let status = reader.read(path) { entries.append((PathUtil.join(path, $0.name), $0.kind == .directory)) }
        if status != 0, status != ENOENT { return "读取 \(PathUtil.display(path)) 失败：\(String(cString: strerror(status)))" }
        var firstError: String?
        for entry in entries {
            if entry.isDirectory {
                if let error = removeTree(entry.path, counter: counter), firstError == nil { firstError = error }
            } else if unlink(entry.path) != 0, errno != ENOENT {
                if firstError == nil { firstError = failure(entry.path) }
            } else {
                counter.increment()
            }
        }
        if rmdir(path) != 0, errno != ENOENT {
            return firstError ?? failure(path)
        }
        counter.increment()
        return firstError
    }

    private static func failure(_ path: String) -> String {
        "删除 \(PathUtil.display(path)) 失败：\(String(cString: strerror(errno)))"
    }
}
