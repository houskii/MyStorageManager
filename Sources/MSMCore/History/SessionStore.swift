import Foundation

public struct ScanSession: Codable, Identifiable, Hashable, Sendable {
    public var id: Int64
    public var root: String
    public var startedAt: Date
    public var finishedAt: Date
    public var mode: String
    public var volumeTotal: Int64
    public var volumeFree: Int64
    public var totalBytes: Int64
    public var totalFiles: Int64
    public var directoriesRead: Int64
    public var note: String?

    public var volumeUsed: Int64 { volumeTotal - volumeFree }
}

public struct SnapshotEntry: Codable, Hashable, Sendable {
    public var path: String
    public var depth: Int
    public var bytes: Int64
    public var files: Int64
    /// 这次扫描因为权限或跳过名单没有展开这个目录，`bytes` 不代表它的大小。
    public var skipped: Bool

    public init(path: String, depth: Int, bytes: Int64, files: Int64, skipped: Bool = false) {
        self.path = path
        self.depth = depth
        self.bytes = bytes
        self.files = files
        self.skipped = skipped
    }
}

/// 扫描快照：每次扫描后按“浅层全记 + 深层只记大目录”的规则落一份路径大小表，
/// 路径字符串去重存在 spath 表里，单次快照只占几百 KB。
public final class SessionStore: @unchecked Sendable {
    let db: SQLiteDatabase

    public init(store: Store) { db = store.db }

    private static let columns = "id, root, started_at, finished_at, mode, volume_total, volume_free, total_bytes, total_files, dirs_read, note"

    private static func read(_ s: SQLiteStatement) -> ScanSession {
        ScanSession(
            id: s.int64(0), root: s.string(1) ?? "", startedAt: Date(timeIntervalSince1970: s.double(2)),
            finishedAt: Date(timeIntervalSince1970: s.double(3)), mode: s.string(4) ?? "",
            volumeTotal: s.int64(5), volumeFree: s.int64(6), totalBytes: s.int64(7), totalFiles: s.int64(8),
            directoriesRead: s.int64(9), note: s.string(10)
        )
    }

    func record(
        root: String, nodeID: Int64, cache: TreeCache, startedAt: Date, mode: ScanMode,
        directoriesRead: Int64, note: String?, minBytes: Int64
    ) throws -> ScanSession {
        let volume = VolumeInfo.of(root)
        return try db.transaction {
            guard let rootNode = try cache.node(id: nodeID) else { throw MSMError("缓存中找不到 \(root)") }
            let finished = Date()
            try db.run("""
            INSERT INTO session(root, started_at, finished_at, mode, volume_total, volume_free, total_bytes, total_files, dirs_read, note)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [root, startedAt.timeIntervalSince1970, finished.timeIntervalSince1970, mode.rawValue, volume.total, volume.free,
                  rootNode.totalBytes, rootNode.totalFiles, directoriesRead, note])
            let sessionID = db.lastInsertRowID
            let pathStatement = try db.cached("INSERT INTO spath(path) VALUES(?) ON CONFLICT(path) DO UPDATE SET path = excluded.path RETURNING id")
            let entryStatement = try db.cached("INSERT OR REPLACE INTO snapshot(session, path, depth, bytes, files, flags) VALUES(?, ?, ?, ?, ?, ?)")
            let shallowMinBytes: Int64 = 1_000_000

            var queue: [(CachedNode, String, Int)] = [(rootNode, root, 0)]
            while let (node, path, depth) = queue.popLast() {
                try pathStatement.bind([path])
                guard try pathStatement.step() else { continue }
                let pathID = pathStatement.int64(0)
                while try pathStatement.step() {}
                let skipped = node.nodeFlags.contains(.skipped) && !node.nodeFlags.contains(.mountPoint) && path != "/System/Volumes"
                try entryStatement.run([sessionID, pathID, depth, node.totalBytes, node.totalFiles, skipped ? NodeFlags.skipped.rawValue : 0])
                for child in try cache.children(of: node.id) {
                    let childPath = PathUtil.join(path, child.name)
                    // 跳过的目录不管大小都留一行，并且不再往下展开。后面的子项可能更小，
                    // 所以不能像普通节点那样一遇到小于阈值的就 break。
                    if child.nodeFlags.contains(.skipped), !child.nodeFlags.contains(.mountPoint), childPath != "/System/Volumes" {
                        try pathStatement.bind([childPath])
                        if try pathStatement.step() {
                            let childPathID = pathStatement.int64(0)
                            while try pathStatement.step() {}
                            try entryStatement.run([
                                sessionID, childPathID, depth + 1, child.totalBytes, child.totalFiles, NodeFlags.skipped.rawValue
                            ])
                        }
                        continue
                    }
                    let limit = depth + 1 <= 2 ? shallowMinBytes : minBytes
                    guard child.totalBytes >= limit else { continue }
                    queue.append((child, childPath, depth + 1))
                }
            }
            // 中间目录可能因为小于快照阈值没有被收进快照，它下面的跳过目录仍要单独补上。
            for skipped in (try? cache.flaggedNodes(.skipped, under: root)) ?? [] {
                guard skipped.path != "/System/Volumes", !skipped.node.nodeFlags.contains(.mountPoint) else { continue }
                try pathStatement.bind([skipped.path])
                guard try pathStatement.step() else { continue }
                let pathID = pathStatement.int64(0)
                while try pathStatement.step() {}
                let depth = skipped.path == root ? 0 : PathUtil.components(of: skipped.path, under: root)?.count ?? 0
                try entryStatement.run([
                    sessionID, pathID, depth, skipped.node.totalBytes, skipped.node.totalFiles, NodeFlags.skipped.rawValue
                ])
            }
            return try session(id: sessionID)!
        }
    }

    public func session(id: Int64) throws -> ScanSession? {
        var result: ScanSession?
        try db.query("SELECT \(Self.columns) FROM session WHERE id = ?", [id]) { result = Self.read($0) }
        return result
    }

    public func sessions(root: String? = nil, limit: Int = 200) throws -> [ScanSession] {
        var result: [ScanSession] = []
        if let root {
            try db.query("SELECT \(Self.columns) FROM session WHERE root = ? ORDER BY finished_at DESC LIMIT ?", [root, limit]) { result.append(Self.read($0)) }
        } else {
            try db.query("SELECT \(Self.columns) FROM session ORDER BY finished_at DESC LIMIT ?", [limit]) { result.append(Self.read($0)) }
        }
        return result
    }

    public func latest(root: String) throws -> ScanSession? {
        try sessions(root: root, limit: 1).first
    }

    /// 同一根路径上，早于给定快照的最近一次。
    public func previous(of session: ScanSession) throws -> ScanSession? {
        var result: ScanSession?
        try db.query("SELECT \(Self.columns) FROM session WHERE root = ? AND finished_at < ? ORDER BY finished_at DESC LIMIT 1",
                     [session.root, session.finishedAt.timeIntervalSince1970]) { result = Self.read($0) }
        return result
    }

    /// 最接近某时间点（之前）的快照，用于“比 7 天前”这类对比。
    public func session(root: String, atOrBefore date: Date) throws -> ScanSession? {
        var result: ScanSession?
        try db.query("SELECT \(Self.columns) FROM session WHERE root = ? AND finished_at <= ? ORDER BY finished_at DESC LIMIT 1",
                     [root, date.timeIntervalSince1970]) { result = Self.read($0) }
        return result
    }

    public func entries(of sessionID: Int64) throws -> [String: SnapshotEntry] {
        var result: [String: SnapshotEntry] = [:]
        try db.query("""
        SELECT p.path, s.depth, s.bytes, s.files, s.flags FROM snapshot s JOIN spath p ON p.id = s.path WHERE s.session = ?
        """, [sessionID]) { s in
            let path = s.string(0) ?? ""
            result[path] = SnapshotEntry(
                path: path, depth: s.int(1), bytes: s.int64(2), files: s.int64(3),
                skipped: (s.int64(4) & NodeFlags.skipped.rawValue) != 0
            )
        }
        return result
    }

    /// 某路径在历次快照中的大小，用于画趋势。
    public func history(of path: String, limit: Int = 60) throws -> [(session: ScanSession, bytes: Int64)] {
        var result: [(ScanSession, Int64)] = []
        try db.query("""
        SELECT \(Self.columns.split(separator: ",").map { "x." + $0.trimmingCharacters(in: .whitespaces) }.joined(separator: ", ")), s.bytes
        FROM snapshot s JOIN spath p ON p.id = s.path JOIN session x ON x.id = s.session
        WHERE p.path = ? ORDER BY x.finished_at DESC LIMIT ?
        """, [path, limit]) { s in
            result.append((Self.read(s), s.int64(11)))
        }
        return result.reversed()
    }

    /// 快照保留：14 天内全留；14~180 天每天留最后一份；更早每周留一份。被清理记录引用的快照始终保留。
    @discardableResult
    public func prune(now: Date = Date()) throws -> Int {
        var referenced = Set<Int64>()
        try db.query("SELECT session_before, session_after FROM cleanup_run") { s in
            if let a = s.optionalInt64(0) { referenced.insert(a) }
            if let b = s.optionalInt64(1) { referenced.insert(b) }
        }
        let calendar = Calendar(identifier: .gregorian)
        var keepers = Set<String>()
        var doomed: [Int64] = []
        for session in try sessions(limit: 100_000) {
            let age = now.timeIntervalSince(session.finishedAt)
            if age < 14 * 86_400 || referenced.contains(session.id) { continue }
            let bucket: String
            if age < 180 * 86_400 {
                let day = calendar.dateComponents([.year, .month, .day], from: session.finishedAt)
                bucket = "\(session.root)|d|\(day.year!)-\(day.month!)-\(day.day!)"
            } else {
                let week = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: session.finishedAt)
                bucket = "\(session.root)|w|\(week.yearForWeekOfYear!)-\(week.weekOfYear!)"
            }
            // sessions() 按时间倒序，每个桶里第一个遇到的就是最后一份。
            if !keepers.insert(bucket).inserted { doomed.append(session.id) }
        }
        for id in doomed { try delete(sessionID: id) }
        return doomed.count
    }

    public func delete(sessionID: Int64) throws {
        try db.transaction {
            try db.run("DELETE FROM snapshot WHERE session = ?", [sessionID])
            try db.run("DELETE FROM session WHERE id = ?", [sessionID])
        }
    }
}
