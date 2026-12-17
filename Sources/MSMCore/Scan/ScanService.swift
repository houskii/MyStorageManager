import Foundation

public enum ScanMode: String, Codable, Sendable {
    case full
    case incremental
}

public struct ScanOutcome: Codable, Sendable {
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
}

public struct VolumeInfo: Codable, Sendable, Hashable {
    public var total: Int64
    public var free: Int64

    public var used: Int64 { total - free }

    public static func of(_ path: String) -> VolumeInfo {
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
    public var config: AppConfig

    public init(store: Store, config: AppConfig) {
        self.store = store
        self.cache = TreeCache(store: store)
        self.sessions = SessionStore(store: store)
        self.config = config
    }

    private typealias Progress = ((ScanProgress) -> Void)?
    private typealias Cancelled = (() -> Bool)?

    public func scan(
        path rawPath: String,
        forceFull: Bool = false,
        recordSession: Bool = true,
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
        let options = ScanOptions(skipPaths: config.effectiveSkipPaths())
        let uuid = FSEventsHistory.volumeUUID(device: info.device)

        // 根节点已经不在缓存里（例如根目录被删后重建）：丢掉这条根记录，按新根处理。
        for root in try cache.roots() where try cache.node(id: root.node) == nil {
            try cache.dropRootRecord(path: root.path)
        }
        let roots = try cache.roots()

        var outcome: ScanOutcome
        if let root = roots.first(where: { $0.path == path }) {
            if let reason = fullScanReason(root: root, uuid: uuid, forceFull: forceFull) {
                outcome = try fullRescan(nodeID: root.node, path: path, rootToUpdate: root, roots: roots, uuid: uuid, options: options, reason: reason, progress: progress, isCancelled: isCancelled)
            } else {
                outcome = try incremental(root: root, scope: path, nodeID: root.node, uuid: uuid, updateCursor: true, options: options, progress: progress, isCancelled: isCancelled)
                    ?? fullRescan(nodeID: root.node, path: path, rootToUpdate: root, roots: roots, uuid: uuid, options: options, reason: "FSEvents 历史不可用", progress: progress, isCancelled: isCancelled)
            }
        } else if let container = roots.filter({ PathUtil.isAncestor($0.path, of: path) }).max(by: { $0.path.count < $1.path.count }) {
            if let nodeID = try cache.nodeID(for: path), let node = try cache.node(id: nodeID), !node.nodeFlags.contains(.skipped) {
                if let reason = fullScanReason(root: container, uuid: uuid, forceFull: forceFull) {
                    outcome = try fullRescan(nodeID: nodeID, path: path, rootToUpdate: nil, roots: roots, uuid: uuid, options: options, reason: reason, progress: progress, isCancelled: isCancelled)
                } else {
                    // 子树刷新不推进根的游标：之后根的增量会再回放一次这些事件，重读是幂等的。
                    outcome = try incremental(root: container, scope: path, nodeID: nodeID, uuid: uuid, updateCursor: false, options: options, progress: progress, isCancelled: isCancelled)
                        ?? fullRescan(nodeID: nodeID, path: path, rootToUpdate: nil, roots: roots, uuid: uuid, options: options, reason: "FSEvents 历史不可用", progress: progress, isCancelled: isCancelled)
                }
            } else {
                outcome = try graft(path: path, container: container, options: options, progress: progress, isCancelled: isCancelled)
            }
        } else {
            outcome = try newRoot(path: path, device: info.device, uuid: uuid, roots: roots, options: options, progress: progress, isCancelled: isCancelled)
        }

        outcome.duration = Date().timeIntervalSince(started)
        if recordSession, let nodeID = try cache.nodeID(for: path) {
            progress?(ScanProgress(directories: outcome.directoriesRead, phase: "生成快照"))
            outcome.session = try sessions.record(
                root: path,
                nodeID: nodeID,
                cache: cache,
                startedAt: started,
                mode: outcome.mode,
                directoriesRead: outcome.directoriesRead,
                note: outcome.reason,
                minBytes: config.snapshotMinBytes
            )
            try? sessions.prune()
        }
        return outcome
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
            directoriesRead: scanned.totalDirs + 1, changedDirectories: 0,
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
            directoriesRead: scanned.totalDirs + 1, changedDirectories: 0,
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
            directoriesRead: scanned.totalDirs + 1, changedDirectories: 0,
            totalBytes: scanned.totalBytes, totalFiles: scanned.totalFiles, session: nil
        )
    }

    /// 返回 nil 表示 FSEvents 不可用，需要调用方回退到全量。
    private func incremental(
        root: ScanRoot, scope: String, nodeID: Int64, uuid: String?, updateCursor: Bool, options: ScanOptions,
        progress: Progress, isCancelled: Cancelled
    ) throws -> ScanOutcome? {
        let nextEventID = FSEventsHistory.currentEventID
        progress?(ScanProgress(phase: "读取上次扫描以来的变更记录"))
        // FSEvents 报告的是解析符号链接后的路径（/tmp → /private/tmp），订阅真实路径再映射回来。
        let watched = FileStat.realPath(scope).map(PathUtil.normalize) ?? scope
        let history = FSEventsHistory.changes(since: root.eventID, under: [watched]) { count in
            progress?(ScanProgress(phase: "读取上次扫描以来的变更记录：已收到 \(count) 条"))
        }
        guard let history, !history.requiresFullRescan else {
            return nil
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
            if exact, change.recursive {
                rescans.insert(nearest.path)
            } else if exact, !FileStat.exists(nearest.path), nearest.path != scope {
                rereads.insert(PathUtil.parent(nearest.path))
            } else {
                rereads.insert(nearest.path)
            }
        }

        // 之前因节流沿用缓存的超大目录：窗口过了就补读，即使这次没有新事件。
        let slowInterval = TimeInterval(max(0, config.slowDirRefreshHours)) * 3600
        for pending in (try? cache.pendingSlowDirectories()) ?? []
        where PathUtil.isSameOrAncestor(scope, of: pending.path) && Date().timeIntervalSince(pending.readAt) >= slowInterval {
            rereads.insert(pending.path)
        }

        let rescanPaths = rescans.sorted()
        func coveredByRescan(_ path: String) -> Bool {
            rescanPaths.contains { $0 != path && PathUtil.isAncestor($0, of: path) }
        }

        var directoriesRead: Int64 = 0
        var processed = 0
        let total = rescans.count + rereads.count
        let scanner = TreeScanner(options: ScanOptions(skipPaths: Set(skip)))
        /// 子树扫描的进度并入整体：目录数在已读基础上累加。
        func subtreeProgress(_ phase: String, _ current: String) -> ((ScanProgress) -> Void)? {
            guard let progress else { return nil }
            let base = directoriesRead
            let step = processed
            return { sub in
                progress(ScanProgress(directories: base + sub.directories, files: sub.files, bytes: sub.bytes, phase: phase, step: step, steps: total, current: current))
            }
        }

        for path in rescanPaths where !coveredByRescan(path) {
            if isCancelled?() ?? false { throw ScanCancelled() }
            // 每次处理前按路径重新定位节点：前面的重读可能已经删除或重建了它。
            guard let id = try cache.nodeID(for: path) else { continue }
            if FileStat.lstat(path)?.isDirectory == true {
                progress?(ScanProgress(directories: directoriesRead, phase: "整体重扫变化较大的目录", step: processed, steps: total, current: path))
                let scanned = try scanner.scan(path: path, rootName: PathUtil.lastComponent(path), progress: subtreeProgress("整体重扫变化较大的目录", path))
                try cache.replaceSubtree(id: id, with: scanned)
                directoriesRead += scanned.totalDirs + 1
            } else if path != scope {
                try cache.removeSubtree(id: id)
            }
            processed += 1
        }

        let reader = DirectoryReader()
        // 浅层优先：父目录重读时新发现的子树会被整体扫描，深层事件随后跳过。
        let ordered = rereads.filter { path in !rescanPaths.contains { PathUtil.isSameOrAncestor($0, of: path) } }
            .sorted { $0.split(separator: "/").count < $1.split(separator: "/").count }
        var freshlyScanned: [String] = []
        var deferred: [String] = []
        let slowDirs = (try? cache.slowDirectories()) ?? [:]
        var lastReport = Date.distantPast
        for path in ordered {
            if isCancelled?() ?? false { throw ScanCancelled() }
            processed += 1
            if Date().timeIntervalSince(lastReport) >= 0.25 {
                lastReport = Date()
                progress?(ScanProgress(directories: directoriesRead, phase: "重读变化过的目录", step: processed, steps: total, current: path))
            }
            if freshlyScanned.contains(where: { PathUtil.isAncestor($0, of: path) }) { continue }
            guard let id = try cache.nodeID(for: path) else { continue }
            if path != scope, let slow = slowDirs[path], Date().timeIntervalSince(slow.readAt) < slowInterval {
                deferred.append(path)
                try? cache.markSlowDirectoryPending(path)
                continue
            }
            let readStarted = Date()
            let added = try reread(
                path: path, id: id, scope: scope, reader: reader, scanner: scanner, skip: Set(skip),
                progress: { child in subtreeProgress("扫描新出现的目录", child) }
            )
            let seconds = Date().timeIntervalSince(readStarted)
            if seconds >= 2 || added.entries >= 50_000 || slowDirs[path] != nil {
                try? cache.markSlowDirectory(path, entries: added.entries, seconds: seconds)
            }
            Debug.slow("重读", path, since: readStarted)
            directoriesRead += added.directories
            freshlyScanned.append(contentsOf: added.newSubtrees)
        }

        if updateCursor {
            try cache.updateRootCursor(path: root.path, uuid: uuid, eventID: nextEventID, full: false)
        }
        let node = try cache.node(id: nodeID)
        var reason = "增量刷新：系统记录了 \(history.eventCount) 条变更，\(total) 个目录需要重读"
        if !deferred.isEmpty {
            reason += "；\(deferred.count) 个超大目录 \(config.slowDirRefreshHours) 小时内统计过，本次沿用缓存（\(deferred.prefix(3).map(PathUtil.display).joined(separator: "、"))）"
        }
        return ScanOutcome(
            path: scope, mode: .incremental, reason: reason,
            duration: 0, directoriesRead: directoriesRead, changedDirectories: total,
            totalBytes: node?.totalBytes ?? 0, totalFiles: node?.totalFiles ?? 0, session: nil, deferred: deferred
        )
    }

    /// 重读单个目录的直接子项，增删子目录并更新自身文件大小。
    /// 同名但 inode 变了的子目录（被整体替换）会整棵重扫。
    private func reread(
        path: String, id: Int64, scope: String, reader: DirectoryReader, scanner: TreeScanner, skip: Set<String>,
        progress: (String) -> ((ScanProgress) -> Void)? = { _ in nil }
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
        let threshold = scanner.options.bigFileThreshold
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
        if status == EACCES || status == EPERM { flags.insert(.denied) } else if status != 0 { flags.insert(.error) }

        var read: Int64 = 1
        var newSubtrees: [String] = []
        let cachedChildren = try cache.children(of: id)
        let cachedByName = Dictionary(cachedChildren.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        if status == 0 {
            for child in cachedChildren where directories[child.name] == nil {
                try cache.removeSubtree(id: child.id)
            }
        }
        for (name, entry) in directories {
            let childPath = PathUtil.join(path, name)
            if let cached = cachedByName[name] {
                let cachedIno = UInt64(bitPattern: cached.ino)
                if cachedIno == 0 {
                    try cache.setInode(id: cached.id, ino: entry.inode)
                } else if cachedIno != entry.inode, entry.device == info.device, !skip.contains(childPath) {
                    let scanned = try scanner.scan(path: childPath, rootName: name, progress: progress(childPath))
                    try cache.replaceSubtree(id: cached.id, with: scanned)
                    read += scanned.totalDirs + 1
                    newSubtrees.append(childPath)
                }
                continue
            }
            if entry.device != info.device {
                let placeholder = ScanNode(name: name, mtime: entry.modified)
                placeholder.flags.insert(.mountPoint)
                try cache.addSubtree(parent: id, scanned: placeholder)
            } else if skip.contains(childPath) {
                let placeholder = ScanNode(name: name, mtime: entry.modified)
                placeholder.flags.insert(.skipped)
                try cache.addSubtree(parent: id, scanned: placeholder)
            } else {
                let scanned = try scanner.scan(path: childPath, rootName: name, progress: progress(childPath))
                try cache.addSubtree(parent: id, scanned: scanned)
                read += scanned.totalDirs + 1
                newSubtrees.append(childPath)
            }
        }
        try cache.updateOwn(id: id, mtime: info.modified, ownBytes: ownBytes, ownFiles: ownFiles, newestOwn: newestOwn, flags: flags, bigFiles: bigFiles)
        return (read, newSubtrees, ownFiles + Int64(directories.count))
    }
}
