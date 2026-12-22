import Foundation

public enum ScanMode: String, Codable, Sendable {
    case full
    case incremental
}

public struct SubtreeCost: Codable, Sendable {
    public var path: String
    public var reason: String
    public var directories: Int64
    public var seconds: TimeInterval
}

public struct ScanOutcome: Codable, Sendable {
    public var slowestSubtrees: [SubtreeCost] = []
    public var path: String
    public var mode: ScanMode
    /// 为什么走全量 / 增量。
    public var reason: String
    public var duration: TimeInterval
    public var directoriesRead: Int64
    public var changedDirectories: Int
    public var totalBytes: Int64
    public var totalFiles: Int64
    public var session: ScanSession?
    /// 因超大目录节流而沿用缓存的目录。
    public var deferred: [String] = []
    public var eventCount: Int?
    public var uniqueChanges: Int?
    public var recursiveScans: Int?
    public var unavailableDirectories: Int?
    /// 可展开的目录占缓存已知目录的比例，不代表文件字节覆盖率。
    public var directoryCoverage: Double?
}

public struct VolumeInfo: Codable, Sendable, Hashable {
    public var total: Int64
    public var free: Int64

    public var used: Int64 { total - free }

    public static func of(_ path: String) -> VolumeInfo {
        let url = URL(fileURLWithPath: path)
        if let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]) {
            let total = values.volumeTotalCapacity.map(Int64.init)
            let free = values.volumeAvailableCapacityForImportantUsage
                ?? values.volumeAvailableCapacity.map(Int64.init)
            if let total, let free, total > 0 {
                return VolumeInfo(total: total, free: max(0, min(total, free)))
            }
        }
        var info = statfs()
        guard statfs(path, &info) == 0 else { return VolumeInfo(total: 0, free: 0) }
        let block = Int64(info.f_bsize)
        return VolumeInfo(total: Int64(info.f_blocks) * block, free: Int64(info.f_bavail) * block)
    }
}

/// 扫描调度：首次全量，之后用 FSEvents 历史增量刷新；每次扫描结束写一份快照。
public final class ScanService: @unchecked Sendable {
    public let store: Store
    public let cache: TreeCache
    public let sessions: SessionStore
    private let configuration: Locked<AppConfig>
    public var config: AppConfig {
        get { configuration.withValue { $0 } }
        set { configuration.withValue { $0 = newValue } }
    }
    var readHistory: (UInt64, [String], ((Int) -> Void)?) -> FSEventsHistory.Result? = {
        FSEventsHistory.changes(since: $0, under: $1, received: $2)
    }

    public init(store: Store, config: AppConfig) {
        self.store = store
        self.cache = TreeCache(store: store)
        self.sessions = SessionStore(store: store)
        self.configuration = Locked(config)
    }

    typealias Progress = ((ScanProgress) -> Void)?
    typealias Cancelled = (() -> Bool)?

    public func scan(
        path rawPath: String,
        forceFull: Bool = false,
        recordSession: Bool = true,
        scheduled: Bool = false,
        progress: ((ScanProgress) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> ScanOutcome {
        guard !rawPath.trimmingCharacters(in: .whitespaces).isEmpty else { throw MSMError("扫描路径为空") }
        let path = PathUtil.normalize(rawPath)
        guard let info = FileStat.lstat(path), info.isDirectory else {
            throw MSMError("不是可扫描的目录：\(path)")
        }
        let started = Date()
        let progress: Progress = progress.map { report in
            { item in
                var item = item
                item.elapsed = Date().timeIntervalSince(started)
                report(item)
            }
        }
        if isCancelled?() == true { throw ScanCancelled() }
        // App 与 CLI 共用锁，校准分批提交之间也不能启动第二个扫描。
        let lock = open(store.paths.database + ".scan.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw MSMError("无法锁定扫描任务") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw MSMError("已有扫描正在进行") }
        let settings = config
        var options = ScanOptions(skipPaths: settings.effectiveSkipPaths())
        options.fullIndexPaths = Set(settings.fullIndexPaths.filter { !$0.isEmpty }.map(PathUtil.normalize))
        let policy = String(decoding: try JSONEncoder().encode([options.skipPaths.sorted(), options.fullIndexPaths.sorted()]), as: UTF8.self)
        let uuid = FSEventsHistory.volumeUUID(device: info.device)
        if let parent = try cache.root(containing: path), parent.path != path,
           try sessions.pendingCalibration(root: parent.path) != nil {
            throw MSMError("请先校准扫描根 \(parent.path)")
        }
        let pending = try sessions.pendingCalibration(root: path)
        do {
            // 显式全量扫描从磁盘重新建立基线，不依赖旧暂存树或事件回放。
            let staged = forceFull ? nil : try pending.map { _ in
                try stageCalibration(path: path, info: info, uuid: uuid, policy: policy, options: options,
                                     progress: progress, isCancelled: isCancelled)
            }
            var result = try store.db.transaction {
                let containing = try cache.root(containing: path)
                var outcome: ScanOutcome
                if let staged, let containing, containing.path == path {
                    outcome = try finishCalibration(staged, root: containing, uuid: uuid, options: options,
                                                    progress: progress, isCancelled: isCancelled)
                } else {
                    outcome = try refresh(path: path, info: info, uuid: uuid, policy: policy, options: options,
                                          forceFull: forceFull, progress: progress, isCancelled: isCancelled)
                    if pending != nil, outcome.mode == .full {
                        // 与新缓存、游标和快照一起提交，失败时仍可继续原来的校准。
                        try discardStage(root: path)
                        try store.db.run("DELETE FROM scan_pending WHERE root = ?", [path])
                    }
                }
                guard let node = try cache.node(path: path),
                      let current = FileStat.lstat(path), current.isDirectory, current.inode == info.inode,
                      current.device == info.device, UInt64(bitPattern: node.ino) == info.inode,
                      node.nodeFlags.isDisjoint(with: [.denied, .error, .mountPoint, .skipped]),
                      FSEventsHistory.volumeUUID(device: info.device) == uuid else {
                    throw MSMError("扫描根不可读取或已变化，保留上次有效快照")
                }
                if containing == nil || containing?.path == path {
                    try store.db.run("INSERT OR REPLACE INTO scan_policy VALUES(?, ?)", [path, policy])
                    try store.db.run("UPDATE scan_root SET device = ? WHERE path = ?", [Int(info.device), path])
                }
                if let containing, containing.path != path, outcome.mode == .full {
                    // 单独重扫子树时可能临时越过排除项，或使用不同的文件索引配置。
                    // 下一次扫描根目录必须重新核对整个范围，不能继续沿用旧策略。
                    if options.skipPaths.contains(where: { PathUtil.isSameOrAncestor($0, of: path) }) {
                        try store.db.run("DELETE FROM scan_policy WHERE root = ?", [containing.path])
                    } else {
                        try store.db.run("DELETE FROM scan_policy WHERE root = ? AND policy != ?", [containing.path, policy])
                    }
                }
                if outcome.mode == .full {
                    for item in try cache.pendingSlowDirectories() where PathUtil.isSameOrAncestor(path, of: item.path) {
                        try store.db.run("UPDATE slow_dir SET pending = 0 WHERE path = ?", [item.path])
                    }
                }
                let missing = try cache.flaggedNodes([.denied, .error, .skipped, .mountPoint], under: path).count
                outcome.unavailableDirectories = missing
                outcome.directoryCoverage = max(0, 1 - Double(missing + outcome.deferred.count) / Double(max(1, node.totalDirs + 1)))
                if missing > 0 { outcome.reason += "，未展开 \(missing) 个目录" }
                if isCancelled?() == true { throw ScanCancelled() }
                if recordSession {
                    progress?(ScanProgress(directories: outcome.directoriesRead, phase: "生成快照"))
                    var coverage = options
                    coverage.fullIndexPaths = options.fullIndexPaths.filter {
                        PathUtil.isSameOrAncestor(path, of: $0) || PathUtil.isAncestor($0, of: path)
                    }
                    outcome.session = try sessions.record(
                        root: path, nodeID: node.id, cache: cache, startedAt: started, mode: outcome.mode,
                        directoriesRead: outcome.directoriesRead, note: (scheduled ? "定时扫描 · " : "") + outcome.reason, minBytes: settings.snapshotMinBytes,
                        options: coverage, volumeUUID: uuid
                    )
                }
                if isCancelled?() == true { throw ScanCancelled() }
                return outcome
            }
            if result.session != nil { _ = try? sessions.prune() }
            result.duration = Date().timeIntervalSince(started)
            return result
        } catch let gap as EventGap {
            try markPending(root: gap.root, reason: gap.reason)
            throw MSMError("\(gap.reason)，\(gap.root) 待校准。已保留上次有效快照，请再次扫描该根目录")
        }
    }

    private func refresh(path: String, info: FileStat.Info, uuid: String?, policy: String, options: ScanOptions,
                         forceFull: Bool, progress: Progress, isCancelled: Cancelled) throws -> ScanOutcome {
        for root in try cache.roots() where try cache.node(id: root.node) == nil {
            try cache.dropRootRecord(path: root.path)
        }
        let roots = try cache.roots()
        guard let root = try cache.root(containing: path) else {
            return try newRoot(path: path, device: info.device, uuid: uuid, roots: roots, options: options,
                               progress: progress, isCancelled: isCancelled)
        }
        guard let node = try cache.node(path: path), !node.nodeFlags.contains(.skipped) else {
            return try graft(path: path, container: root, options: options, progress: progress, isCancelled: isCancelled)
        }
        let samePolicy = try store.db.scalarInt("SELECT 1 FROM scan_policy WHERE root = ? AND policy = ?", [root.path, policy]) == 1
        var reason = fullScanReason(root: root, uuid: uuid, forceFull: forceFull)
        if !samePolicy { reason = "扫描范围或索引设置已变化" }
        if UInt64(bitPattern: node.ino) != info.inode || root.device != info.device { reason = "目录或卷已替换" }
        if let reason {
            return try fullRescan(nodeID: node.id, path: path, rootToUpdate: root.path == path ? root : nil,
                                  roots: roots, uuid: uuid, options: options, reason: reason,
                                  progress: progress, isCancelled: isCancelled)
        }
        return try incremental(root: root, scope: path, nodeID: node.id, uuid: uuid, updateCursor: path == root.path,
                               options: options, progress: progress, isCancelled: isCancelled)
    }

    private func fullScanReason(root: ScanRoot, uuid: String?, forceFull: Bool) -> String? {
        if forceFull { return "手动要求全量扫描" }
        if root.eventID == 0 { return "缺少 FSEvents 游标" }
        if uuid == nil || root.fseventsUUID != uuid { return "卷的 FSEvents 数据库已变化" }
        return nil
    }

    private func newRoot(
        path: String, device: Int32, uuid: String?, roots: [ScanRoot], options: ScanOptions,
        progress: Progress, isCancelled: Cancelled
    ) throws -> ScanOutcome {
        let eventID = FSEventsHistory.currentEventID
        let scanner = TreeScanner(options: options)
        let scanned = try scanner.scan(path: path, progress: progress, isCancelled: isCancelled)
        progress?(ScanProgress(directories: scanned.totalDirs, files: scanned.totalFiles, bytes: scanned.totalBytes, phase: "写入缓存"))
        for contained in roots where PathUtil.isAncestor(path, of: contained.path) {
            try cache.dropRoot(contained)
        }
        _ = try cache.insertRoot(path: path, scanned: scanned, device: device, uuid: uuid, eventID: eventID)
        return ScanOutcome(
            path: path, mode: .full, reason: "首次扫描该路径", duration: 0,
            directoriesRead: scanned.directoriesRead, changedDirectories: 0,
            totalBytes: scanned.totalBytes, totalFiles: scanned.totalFiles, session: nil
        )
    }

    private func fullRescan(
        nodeID: Int64, path: String, rootToUpdate: ScanRoot?, roots: [ScanRoot], uuid: String?, options: ScanOptions, reason: String,
        progress: Progress, isCancelled: Cancelled
    ) throws -> ScanOutcome {
        let eventID = FSEventsHistory.currentEventID
        let scanner = TreeScanner(options: options)
        let scanned = try scanner.scan(path: path, progress: progress, isCancelled: isCancelled)
        progress?(ScanProgress(directories: scanned.totalDirs, files: scanned.totalFiles, bytes: scanned.totalBytes, phase: "写入缓存"))
        // 被这次全量覆盖的嵌套根已经过时，删掉以免查询时优先命中旧数据。
        for contained in roots where PathUtil.isAncestor(path, of: contained.path) {
            try cache.dropRoot(contained)
        }
        try cache.replaceSubtree(id: nodeID, with: scanned)
        if let rootToUpdate {
            try cache.updateRootCursor(path: rootToUpdate.path, uuid: uuid, eventID: eventID, full: true)
        }
        return ScanOutcome(
            path: path, mode: .full, reason: reason, duration: 0,
            directoriesRead: scanned.directoriesRead, changedDirectories: 0,
            totalBytes: scanned.totalBytes, totalFiles: scanned.totalFiles, session: nil
        )
    }

    /// 已扫描根下面、但缓存里没有（新目录）或只是跳过占位的路径：扫描后嫁接进已有的树，而不是另起一个嵌套根。
    private func graft(path: String, container: ScanRoot, options: ScanOptions, progress: Progress, isCancelled: Cancelled) throws -> ScanOutcome {
        var graftOptions = options
        graftOptions.skipPaths = options.skipPaths.filter { !PathUtil.isSameOrAncestor($0, of: path) }
        let scanned = try TreeScanner(options: graftOptions).scan(path: path, rootName: PathUtil.lastComponent(path), progress: progress, isCancelled: isCancelled)
        if let id = try cache.nodeID(for: path) {
            try cache.replaceSubtree(id: id, with: scanned)
        } else if let parentID = try cache.nodeID(for: PathUtil.parent(path)) {
            try cache.addSubtree(parent: parentID, scanned: scanned)
        } else {
            throw MSMError("\(PathUtil.display(path)) 的上级目录还不在缓存里，请先刷新 \(PathUtil.display(container.path))")
        }
        return ScanOutcome(
            path: path, mode: .full, reason: "补扫 \(PathUtil.display(container.path)) 缓存中缺失的目录", duration: 0,
            directoriesRead: scanned.directoriesRead, changedDirectories: 0,
            totalBytes: scanned.totalBytes, totalFiles: scanned.totalFiles, session: nil
        )
    }

    func incremental(
        root: ScanRoot, scope: String, nodeID: Int64, uuid: String?, updateCursor: Bool, options: ScanOptions, replay: Bool = false,
        progress: Progress, isCancelled: Cancelled
    ) throws -> ScanOutcome {
        let nextEventID = FSEventsHistory.currentEventID
        progress?(ScanProgress(phase: "读取上次扫描以来的变更记录"))
        // FSEvents 报告的是解析符号链接后的路径（/tmp → /private/tmp），订阅真实路径再映射回来。
        let watched = FileStat.realPath(scope).map(PathUtil.normalize) ?? scope
        let history = readHistory(root.eventID, [watched]) { count in
            progress?(ScanProgress(phase: "读取上次扫描以来的变更记录：已收到 \(count) 条"))
        }
        if isCancelled?() == true { throw ScanCancelled() }
        let recursiveRoot = history?.changes.contains { $0.recursive && PathUtil.isSameOrAncestor($0.path, of: watched) } == true
        // 校准回放也可能丢事件（根上的 MustScanSubDirs | UserDropped）或超时。
        // 不能发布漏掉期间变更的暂存树。重新从头扫描一次，以这次开扫前的游标为准。
        if replay, scope == root.path, history == nil || recursiveRoot {
            progress?(ScanProgress(phase: "校准期间变更记录不完整，重新全量扫描"))
            return try fullRescan(nodeID: nodeID, path: scope, rootToUpdate: root, roots: cache.roots(),
                                  uuid: uuid, options: options, reason: "校准期间变更记录不完整，已重新全量扫描",
                                  progress: progress, isCancelled: isCancelled)
        }
        guard let history, nextEventID >= root.eventID, !history.requiresFullRescan, !recursiveRoot else {
            throw EventGap(root: root.path, reason: "事件历史缺失或扫描根发生变化")
        }
        func mapped(_ path: String) -> String {
            guard watched != scope, PathUtil.isSameOrAncestor(watched, of: path) else { return path }
            return scope + path.dropFirst(watched.count)
        }

        // 用户明确扫描的范围不受跳过名单影响。
        let skip = options.skipPaths.filter { !PathUtil.isSameOrAncestor($0, of: scope) }
        func isSkipped(_ path: String) -> Bool {
            skip.contains { PathUtil.isSameOrAncestor($0, of: path) }
        }

        // 把每个变更映射到“最近的已缓存目录”：新目录由父目录重读时发现并全量扫描。
        var rereads = Set<String>()
        var rescans = Set<String>()
        for change in history.changes {
            let changed = mapped(change.path)
            guard PathUtil.isSameOrAncestor(scope, of: changed), !isSkipped(changed) else { continue }
            guard let nearest = try cache.nearestCachedAncestor(of: changed),
                  PathUtil.isSameOrAncestor(scope, of: nearest.path),
                  let node = try cache.node(id: nearest.id) else { continue }
            if node.nodeFlags.contains(.skipped) || node.nodeFlags.contains(.mountPoint) { continue }
            let exact = nearest.path == changed
            let live = exact ? FileStat.lstat(nearest.path) : nil
            if exact, let live, live.isDirectory, live.device != root.device {
                if nearest.path == scope {
                    throw EventGap(root: root.path, reason: "挂载点已变化")
                }
                let placeholder = ScanNode(name: PathUtil.lastComponent(nearest.path), mtime: live.modified)
                placeholder.ino = live.inode
                placeholder.flags.insert(.mountPoint)
                try cache.replaceSubtree(id: nearest.id, with: placeholder)
                continue
            }
            if exact, live?.isDirectory == true, change.recursive || live?.inode != UInt64(bitPattern: node.ino) {
                rescans.insert(nearest.path)
            } else if exact, live?.isDirectory != true, nearest.path != scope {
                rereads.insert(PathUtil.parent(nearest.path))
            } else {
                rereads.insert(nearest.path)
            }
        }

        // 之前因节流沿用缓存的超大目录：窗口过了就补读，即使这次没有新事件。
        let slowInterval = replay ? 0 : TimeInterval(max(0, config.slowDirRefreshHours)) * 3600
        for pending in try cache.pendingSlowDirectories()
        where PathUtil.isSameOrAncestor(scope, of: pending.path) && !isSkipped(pending.path) {
            rereads.insert(pending.path)
        }
        let rescanPaths = rescans.filter { !FSEventsHistory.covered($0, by: rescans, includingSelf: false) }.sorted()
        let ordered = rereads.filter { !FSEventsHistory.covered($0, by: rescans) }.sorted {
            let a = $0.split(separator: "/").count, b = $1.split(separator: "/").count
            return a == b ? $0 < $1 : a < b
        }
        var directoriesRead: Int64 = 0
        var processed = 0
        let total = rescanPaths.count + ordered.count
        var subtreeOptions = options
        subtreeOptions.skipPaths = Set(skip)
        let scanner = TreeScanner(options: subtreeOptions)
        /// 子树扫描的进度并入整体：目录数在已读基础上累加。
        func subtreeProgress(_ phase: String, _ current: String) -> ((ScanProgress) -> Void)? {
            guard let progress else { return nil }
            let base = directoriesRead
            let step = processed
            return { sub in
                progress(ScanProgress(directories: base + sub.directories, files: sub.files, bytes: sub.bytes, phase: phase, step: step, steps: total, current: current))
            }
        }

        var costs: [SubtreeCost] = []
        func measure(_ path: String, _ reason: String, _ start: TimeInterval, _ count: Int64) {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if costs.count == 10 && elapsed <= (costs.last?.seconds ?? 0) { return }
            costs.append(SubtreeCost(path: path, reason: reason, directories: count, seconds: elapsed))
            costs.sort { $0.seconds > $1.seconds }
            if costs.count > 10 { costs.removeLast() }
        }
        for path in rescanPaths {
            if isCancelled?() ?? false { throw ScanCancelled() }
            // 每次处理前按路径重新定位节点：前面的重读可能已经删除或重建了它。
            guard let id = try cache.nodeID(for: path) else { continue }
            if FileStat.lstat(path)?.isDirectory == true {
                progress?(ScanProgress(directories: directoriesRead, phase: "整体重扫变化较大的目录", step: processed + 1, steps: total, current: path))
                let started = ProcessInfo.processInfo.systemUptime
                do {
                    let scanned = try scanner.scan(path: path, rootName: PathUtil.lastComponent(path), progress: subtreeProgress("整体重扫变化较大的目录", path), isCancelled: isCancelled)
                    try cache.replaceSubtree(id: id, with: scanned)
                    directoriesRead += scanned.directoriesRead
                    measure(path, "递归事件", started, scanned.directoriesRead)
                } catch is ScanCancelled {
                    throw ScanCancelled()
                } catch {
                    if path == scope { throw error }
                    if FileStat.lstat(path)?.isDirectory != true {
                        try cache.removeSubtree(id: id)
                    } else {
                        try store.db.run("UPDATE node SET flags = flags | ? WHERE id = ?", [NodeFlags.error.rawValue, id])
                    }
                }
            } else if path != scope {
                try cache.removeSubtree(id: id)
            }
            processed += 1
        }

        let reader = DirectoryReader()
        // 浅层优先：父目录重读时新发现的子树会被整体扫描，深层事件随后跳过。
        var freshlyScanned = Set<String>()
        var deferred: [String] = []
        let slowDirs = try cache.slowDirectories()
        var lastReport = Date.distantPast
        for path in ordered {
            if isCancelled?() ?? false { throw ScanCancelled() }
            processed += 1
            if Date().timeIntervalSince(lastReport) >= 0.25 {
                lastReport = Date()
                progress?(ScanProgress(directories: directoriesRead, phase: "重读变化过的目录", step: processed, steps: total, current: path))
            }
            if FSEventsHistory.covered(path, by: freshlyScanned) { continue }
            guard let id = try cache.nodeID(for: path) else { continue }
            if path != scope, let slow = slowDirs[path], Date().timeIntervalSince(slow.readAt) < slowInterval {
                deferred.append(path)
                try cache.markSlowDirectoryPending(path)
                continue
            }
            let readStarted = Date()
            let added = try reread(
                path: path, id: id, scope: scope, reader: reader, scanner: scanner, skip: Set(skip),
                isCancelled: isCancelled, measure: measure, progress: { child in subtreeProgress("扫描新出现的目录", child) }
            )
            let seconds = Date().timeIntervalSince(readStarted)
            if seconds >= 2 || added.entries >= 50_000 || slowDirs[path] != nil {
                try cache.markSlowDirectory(path, entries: added.entries, seconds: seconds)
            }
            Debug.slow("重读", path, since: readStarted)
            directoriesRead += added.directories
            freshlyScanned.formUnion(added.newSubtrees)
        }

        if updateCursor {
            try cache.updateRootCursor(path: root.path, uuid: uuid, eventID: nextEventID, full: false)
        }
        let node = try cache.node(id: nodeID)
        var reason = "增量刷新：系统记录了 \(history.eventCount) 条变更，合并后 \(total) 个目录需要重读（递归 \(rescanPaths.count) 个）"
        if !deferred.isEmpty {
            reason += "；\(deferred.count) 个超大目录 \(config.slowDirRefreshHours) 小时内统计过，本次沿用缓存（\(deferred.prefix(3).map(PathUtil.display).joined(separator: "、"))）"
        }
        return ScanOutcome(
            slowestSubtrees: costs, path: scope, mode: .incremental, reason: reason,
            duration: 0, directoriesRead: directoriesRead, changedDirectories: total,
            totalBytes: node?.totalBytes ?? 0, totalFiles: node?.totalFiles ?? 0, session: nil, deferred: deferred, eventCount: history.eventCount,
            uniqueChanges: history.changes.count, recursiveScans: rescanPaths.count + freshlyScanned.count
        )
    }

    /// 重读单个目录的直接子项，增删子目录并更新自身文件大小。
    /// 同名但 inode 变了的子目录（被整体替换）会整棵重扫。
    private func reread(
        path: String, id: Int64, scope: String, reader: DirectoryReader, scanner: TreeScanner, skip: Set<String>,
        isCancelled: Cancelled, measure: (String, String, TimeInterval, Int64) -> Void, progress: (String) -> ((ScanProgress) -> Void)? = { _ in nil }
    ) throws -> (directories: Int64, newSubtrees: [String], entries: Int64) {
        guard let info = FileStat.lstat(path), info.isDirectory else {
            if path != scope { try cache.removeSubtree(id: id) }
            return (0, [], 0)
        }
        var ownBytes: Int64 = 0
        var ownFiles: Int64 = 0
        var newestOwn: Int64 = 0
        var flags: NodeFlags = []
        var bigFiles: [BigFile] = []
        var directories: [String: DirectoryEntry] = [:]
        let threshold = scanner.options.fileThreshold(in: path)
        let status = reader.read(path) { entry in
            if entry.kind == .directory {
                directories[entry.name] = entry
                if entry.name == ".git" { flags.insert(.gitRoot) }
            } else {
                let size = TreeScanner.chargedBytes(entry)
                ownBytes += size
                ownFiles += 1
                newestOwn = max(newestOwn, entry.modified)
                if size >= threshold {
                    bigFiles.append(BigFile(name: entry.name, bytes: size, modified: entry.modified))
                }
                if entry.name == ".git" { flags.formUnion([.gitRoot, .gitLink]) }
            }
        }
        if status != 0 {
            if path == scope {
                throw MSMError("重读目录失败（\(status)）：\(path)，已保留上次快照")
            }
            if status == ENOENT || status == ENOTDIR {
                try cache.removeSubtree(id: id)
                return (0, [], 0)
            }
            // 子目录无权限（如 EACCES=13 / EPERM=1）或瞬时读取错误：保留已有大小并打标记跳过，不阻断整次扫描。
            let issue: NodeFlags = (status == EACCES || status == EPERM) ? .denied : .error
            try store.db.run("UPDATE node SET flags = flags | ? WHERE id = ?", [issue.rawValue, id])
            return (1, [], 0)
        }

        var read: Int64 = 1
        var newSubtrees: [String] = []
        let cachedChildren = try cache.children(of: id, limit: -1)
        let cachedByName = Dictionary(cachedChildren.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for child in cachedChildren where directories[child.name] == nil {
            try cache.removeSubtree(id: child.id)
        }
        for (name, entry) in directories {
            let childPath = PathUtil.join(path, name)
            if let cached = cachedByName[name] {
                if entry.device != info.device || skip.contains(childPath) {
                    let placeholder = ScanNode(name: name, mtime: entry.modified)
                    placeholder.ino = entry.inode
                    placeholder.flags = entry.device != info.device ? .mountPoint : .skipped
                    if cached.nodeFlags != placeholder.flags || UInt64(bitPattern: cached.ino) != entry.inode {
                        try cache.replaceSubtree(id: cached.id, with: placeholder)
                    }
                    continue
                }
                let cachedIno = UInt64(bitPattern: cached.ino)
                if cachedIno != entry.inode || !cached.nodeFlags.isDisjoint(with: [.mountPoint, .skipped]) {
                    let started = ProcessInfo.processInfo.systemUptime
                    do {
                        let scanned = try scanner.scan(path: childPath, rootName: name, progress: progress(childPath), isCancelled: isCancelled)
                        try cache.replaceSubtree(id: cached.id, with: scanned)
                        measure(childPath, "目录替换", started, scanned.directoriesRead)
                        read += scanned.directoriesRead
                        newSubtrees.append(childPath)
                    } catch is ScanCancelled {
                        throw ScanCancelled()
                    } catch {
                        if FileStat.lstat(childPath)?.isDirectory != true {
                            try cache.removeSubtree(id: cached.id)
                        } else {
                            try store.db.run("UPDATE node SET flags = flags | ? WHERE id = ?", [NodeFlags.error.rawValue, cached.id])
                        }
                    }
                }
                continue
            }
            if entry.device != info.device {
                let placeholder = ScanNode(name: name, mtime: entry.modified)
                placeholder.ino = entry.inode
                placeholder.flags.insert(.mountPoint)
                try cache.addSubtree(parent: id, scanned: placeholder)
            } else if skip.contains(childPath) {
                let placeholder = ScanNode(name: name, mtime: entry.modified)
                placeholder.ino = entry.inode
                placeholder.flags.insert(.skipped)
                try cache.addSubtree(parent: id, scanned: placeholder)
            } else {
                let started = ProcessInfo.processInfo.systemUptime
                do {
                    let scanned = try scanner.scan(path: childPath, rootName: name, progress: progress(childPath), isCancelled: isCancelled)
                    try cache.addSubtree(parent: id, scanned: scanned)
                    measure(childPath, "新增目录", started, scanned.directoriesRead)
                    read += scanned.directoriesRead
                    newSubtrees.append(childPath)
                } catch is ScanCancelled {
                    throw ScanCancelled()
                } catch {
                    if FileStat.lstat(childPath)?.isDirectory == true {
                        let placeholder = ScanNode(name: name, mtime: entry.modified)
                        placeholder.ino = entry.inode
                        placeholder.flags.insert(.error)
                        try cache.addSubtree(parent: id, scanned: placeholder)
                    }
                }
            }
        }
        try cache.updateOwn(id: id, mtime: info.modified, ownBytes: ownBytes, ownFiles: ownFiles, newestOwn: newestOwn, flags: flags, bigFiles: bigFiles)
        return (read, newSubtrees, ownFiles + Int64(directories.count))
    }
}
