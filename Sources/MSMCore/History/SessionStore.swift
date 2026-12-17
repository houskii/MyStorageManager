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

    public var scheduled: Bool { note?.hasPrefix("定时扫描 · ") == true }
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
/// 路径去重存在 spath 表中，目录和文件共用按路径变化的版本记录。
public final class SessionStore: @unchecked Sendable {
    let db: SQLiteDatabase
    let databasePath: String

    public init(store: Store) {
        db = store.db
        databasePath = store.paths.database
    }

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
        directoriesRead: Int64, note: String?, minBytes: Int64, options: ScanOptions = ScanOptions(), volumeUUID: String? = nil
    ) throws -> ScanSession {
        let volume = VolumeInfo.of(root)
        return try db.scanWrite {
            guard try pendingCalibration(root: root) == nil,
                  try !cache.pendingSlowDirectories().contains(where: { PathUtil.isSameOrAncestor(root, of: $0.path) })
            else { throw MSMError("仍有待校准目录，保留上次有效快照") }
            guard let rootNode = try cache.node(id: nodeID) else { throw MSMError("缓存中找不到 \(root)") }
            let finished = Date()
            try db.run("""
            INSERT INTO session(root, started_at, finished_at, mode, volume_total, volume_free, total_bytes, total_files, dirs_read, note)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [root, startedAt.timeIntervalSince1970, finished.timeIntervalSince1970, mode.rawValue, volume.total, volume.free,
                  rootNode.totalBytes, rootNode.totalFiles, directoriesRead, note])
            let sessionID = db.lastInsertRowID
            try writeVersions(session: sessionID, root: root, nodeID: nodeID, cache: cache, minBytes: minBytes,
                              fileMin: options.bigFileThreshold, fullPaths: options.fullIndexPaths.sorted(), uuid: volumeUUID)
            try db.run("UPDATE session SET finished_at = ? WHERE id = ?", [Date().timeIntervalSince1970, sessionID])
            guard let recorded = try session(id: sessionID) else { throw MSMError("快照写入失败") }
            return recorded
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
            try db.query("SELECT \(Self.columns) FROM session WHERE root = ? ORDER BY finished_at DESC, id DESC LIMIT ?", [root, limit]) { result.append(Self.read($0)) }
        } else {
            try db.query("SELECT \(Self.columns) FROM session ORDER BY finished_at DESC, id DESC LIMIT ?", [limit]) { result.append(Self.read($0)) }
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
        var result = try versionEntries(sessionID, files: false)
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
        FROM (
          SELECT s.session, s.bytes FROM snapshot s JOIN spath p ON p.id = s.path WHERE p.path = ?1
          UNION ALL
          SELECT i.session, v.bytes FROM spath p JOIN snapshot_version v ON v.path = p.id
          JOIN snapshot_index i ON i.root = v.root AND i.session >= v.first AND (v.stop IS NULL OR i.session < v.stop)
          WHERE p.path = ?1
        ) s JOIN session x ON x.id = s.session
        ORDER BY x.finished_at DESC LIMIT ?2
        """, [path, limit]) { s in
            result.append((Self.read(s), s.int64(11)))
        }
        return result.reversed()
    }

    /// 快照保留：14 天内全留；14~180 天每天留最后一份；更早每周留一份。被清理记录引用的快照始终保留。
    @discardableResult
    public func prune(now: Date = Date()) throws -> Int {
        try db.scanWrite { try pruneLocked(now: now) }
    }

    private func pruneLocked(now: Date) throws -> Int {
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
        for id in doomed { try removeOne(id) }
        if !doomed.isEmpty { try removeUnusedPaths() }
        return doomed.count
    }

    private func removeOne(_ id: Int64) throws {
        try rebaseVersions(removing: id)
        // SQLite 可以复用最后一份快照的编号，清理记录不能误指向新快照。
        try db.run("UPDATE cleanup_run SET session_before = NULL WHERE session_before = ?", [id])
        try db.run("UPDATE cleanup_run SET session_after = NULL WHERE session_after = ?", [id])
        try db.run("DELETE FROM snapshot WHERE session = ?", [id])
        try db.run("DELETE FROM session WHERE id = ?", [id])
    }

    private func removeUnusedPaths() throws {
        try db.execute("""
        DELETE FROM spath WHERE id NOT IN (
            SELECT path FROM snapshot UNION SELECT path FROM snapshot_version
            UNION SELECT root FROM snapshot_index UNION SELECT root FROM snapshot_version
        )
        """)
    }

    public func delete(sessionID: Int64) throws {
        guard let existing = try session(id: sessionID) else { return }
        try deleteSnapshots(.one(existing))
    }

    /// 以确认时看到的列表为准。其他进程在确认期间创建的快照不能被一并删除。
    public func deleteSnapshots(_ request: SnapshotRemoval) throws {
        let lock = open(databasePath + ".scan.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw MSMError("无法获取快照写入锁") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw MSMError("扫描进行中，请稍后重试") }
        try db.scanWrite {
            guard try db.scalarInt("SELECT 1 FROM cleanup_run WHERE finished_at IS NULL LIMIT 1") == nil else {
                throw MSMError("清理进行中，请稍后重试")
            }
            let stale = MSMError("快照列表已变化，请重新确认")
            switch request {
            case .one(let expected):
                guard try session(id: expected.id) == expected else { throw stale }
                try removeOne(expected.id)
                try removeUnusedPaths()
            case .all(let expected):
                guard try sessions(limit: -1) == expected else { throw stale }
                try db.execute("""
                UPDATE cleanup_run SET session_before = NULL, session_after = NULL
                WHERE session_before IS NOT NULL OR session_after IS NOT NULL;
                DELETE FROM snapshot_version;
                DELETE FROM snapshot_index;
                DELETE FROM snapshot;
                DELETE FROM session;
                DELETE FROM spath;
                """)
            }
        }
    }
}

public enum SnapshotRemoval: Sendable {
    case one(ScanSession)
    case all([ScanSession])
}
