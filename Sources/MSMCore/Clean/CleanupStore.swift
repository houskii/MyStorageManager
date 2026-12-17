import Foundation

public enum ItemStatus: String, Codable, Sendable {
    case succeeded, failed, skipped

    public var title: String {
        switch self {
        case .succeeded: "成功"
        case .failed: "失败"
        case .skipped: "跳过"
        }
    }
}

public struct CleanupRunRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: Int64
    public var startedAt: Date
    public var finishedAt: Date?
    /// 还在执行中（结束时才写入清理后的实测数据）。
    public var isRunning: Bool { finishedAt == nil }
    public var title: String
    public var source: String
    public var deletionMode: String
    public var volumeFreeBefore: Int64
    public var volumeFreeAfter: Int64
    public var estimatedBytes: Int64
    public var measuredBefore: Int64
    public var measuredAfter: Int64
    public var succeeded: Int
    public var failed: Int
    public var skipped: Int
    public var sessionBefore: Int64?
    public var sessionAfter: Int64?

    /// 目标路径实际减少的量（移入废纸篓也算，但那部分清空废纸篓前不释放）。
    public var removedBytes: Int64 { max(0, measuredBefore - measuredAfter) }
    /// 卷可用空间的变化，最接近“真正释放了多少”。
    public var volumeGain: Int64 { volumeFreeAfter - volumeFreeBefore }
}

public struct CleanupItemRecord: Codable, Identifiable, Hashable, Sendable {
    public var id: String { "\(run)-\(seq)" }
    public var run: Int64
    public var seq: Int
    public var path: String
    public var ruleID: String?
    public var kind: String
    public var action: String
    public var bytesBefore: Int64
    public var bytesAfter: Int64
    public var status: ItemStatus
    public var message: String?
    public var detail: String?
    /// 删除时记录。旧版 path 未区分文件和目录，不能靠现在的文件系统反推。
    public var type: String? = nil

    public var removedBytes: Int64 { max(0, bytesBefore - bytesAfter) }
}

/// 一条历史清理与某路径的关系，用于“这里之前清理过吗”。
public struct CleanupHistoryHit: Codable, Hashable, Sendable {
    public enum Relation: String, Codable, Sendable { case same, inside, contains }

    public var runID: Int64
    public var date: Date
    public var source: String
    public var path: String
    public var removedBytes: Int64
    public var relation: Relation
}

public final class CleanupStore: @unchecked Sendable {
    let db: SQLiteDatabase

    public init(store: Store) { db = store.db }

    private static let runColumns = """
    id, started_at, finished_at, title, source, deletion_mode, volume_free_before, volume_free_after, estimated_bytes,
    measured_before, measured_after, succeeded, failed, skipped, session_before, session_after
    """

    private static func readRun(_ s: SQLiteStatement) -> CleanupRunRecord {
        CleanupRunRecord(
            id: s.int64(0), startedAt: Date(timeIntervalSince1970: s.double(1)),
            finishedAt: s.optionalDouble(2).map(Date.init(timeIntervalSince1970:)), title: s.string(3) ?? "",
            source: s.string(4) ?? "msm", deletionMode: s.string(5) ?? "", volumeFreeBefore: s.int64(6), volumeFreeAfter: s.int64(7),
            estimatedBytes: s.int64(8), measuredBefore: s.int64(9), measuredAfter: s.int64(10),
            succeeded: s.int(11), failed: s.int(12), skipped: s.int(13), sessionBefore: s.optionalInt64(14), sessionAfter: s.optionalInt64(15)
        )
    }

    private static let itemColumns = "run, seq, path, rule_id, kind, action, bytes_before, bytes_after, status, message, detail"

    // 在第一次写入时升级旧库。只查询历史时不需要改表。
    private func hasItemType() throws -> Bool {
        try db.scalarInt("SELECT 1 FROM pragma_table_info('cleanup_item') WHERE name = 'item_type'") != nil
    }

    private static func readItem(_ s: SQLiteStatement) -> CleanupItemRecord {
        CleanupItemRecord(
            run: s.int64(0), seq: s.int(1), path: s.string(2) ?? "", ruleID: s.string(3), kind: s.string(4) ?? "",
            action: s.string(5) ?? "", bytesBefore: s.int64(6), bytesAfter: s.int64(7),
            status: ItemStatus(rawValue: s.string(8) ?? "") ?? .failed, message: s.string(9), detail: s.string(10), type: s.string(11)
        )
    }

    func beginRun(title: String, source: String = "msm", mode: DeletionMode, volumeFree: Int64, estimated: Int64, sessionBefore: Int64?, startedAt: Date = Date(), externalID: String? = nil) throws -> Int64 {
        try db.sync {
            try db.run("""
            INSERT INTO cleanup_run(started_at, title, source, deletion_mode, volume_free_before, estimated_bytes, session_before, external_id)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?)
            """, [startedAt.timeIntervalSince1970, title, source, mode.rawValue, volumeFree, estimated, sessionBefore, externalID])
            return db.lastInsertRowID
        }
    }

    func addItem(_ item: CleanupItemRecord) throws {
        if try !hasItemType() {
            try db.sync {
                // 另一进程可能正好完成了升级。
                do { try db.execute("ALTER TABLE cleanup_item ADD COLUMN item_type TEXT") }
                catch { if try !hasItemType() { throw error } }
            }
        }
        try db.run("""
        INSERT OR REPLACE INTO cleanup_item(run, seq, path, rule_id, kind, action, bytes_before, bytes_after, status, message, detail, item_type)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, [item.run, item.seq, item.path, item.ruleID, item.kind, item.action, item.bytesBefore, item.bytesAfter, item.status.rawValue, item.message, item.detail, item.type])
    }

    func finishRun(id: Int64, finishedAt: Date = Date(), volumeFree: Int64, measuredBefore: Int64, measuredAfter: Int64, succeeded: Int, failed: Int, skipped: Int, sessionAfter: Int64?) throws {
        try db.run("""
        UPDATE cleanup_run SET finished_at = ?, volume_free_after = ?, measured_before = ?, measured_after = ?, succeeded = ?, failed = ?, skipped = ?, session_after = ?
        WHERE id = ?
        """, [finishedAt.timeIntervalSince1970, volumeFree, measuredBefore, measuredAfter, succeeded, failed, skipped, sessionAfter, id])
    }

    public func runs(limit: Int = 200) throws -> [CleanupRunRecord] {
        var result: [CleanupRunRecord] = []
        try db.query("SELECT \(Self.runColumns) FROM cleanup_run ORDER BY started_at DESC LIMIT ?", [limit]) { result.append(Self.readRun($0)) }
        return result
    }

    public func run(id: Int64) throws -> CleanupRunRecord? {
        var result: CleanupRunRecord?
        try db.query("SELECT \(Self.runColumns) FROM cleanup_run WHERE id = ?", [id]) { result = Self.readRun($0) }
        return result
    }

    public func runs(between start: Date, and end: Date) throws -> [CleanupRunRecord] {
        var result: [CleanupRunRecord] = []
        try db.query("SELECT \(Self.runColumns) FROM cleanup_run WHERE started_at > ? AND started_at <= ? ORDER BY started_at", [start.timeIntervalSince1970, end.timeIntervalSince1970]) {
            result.append(Self.readRun($0))
        }
        return result
    }

    public func items(run: Int64) throws -> [CleanupItemRecord] {
        var result: [CleanupItemRecord] = []
        let typeColumn = try hasItemType() ? "item_type" : "NULL"
        try db.query("SELECT \(Self.itemColumns), \(typeColumn) FROM cleanup_item WHERE run = ? ORDER BY seq", [run]) { result.append(Self.readItem($0)) }
        return result
    }

    /// 所有成功的历史清理项，供报告做路径匹配。
    public func successfulItems() throws -> [(item: CleanupItemRecord, date: Date, source: String)] {
        var result: [(CleanupItemRecord, Date, String)] = []
        let typeColumn = try hasItemType() ? "i.item_type" : "NULL"
        try db.query("""
        SELECT i.run, i.seq, i.path, i.rule_id, i.kind, i.action, i.bytes_before, i.bytes_after, i.status, i.message, i.detail, \(typeColumn), r.started_at, r.source
        FROM cleanup_item i JOIN cleanup_run r ON r.id = i.run WHERE i.status = 'succeeded' ORDER BY r.started_at
        """) { s in
            result.append((Self.readItem(s), Date(timeIntervalSince1970: s.double(12)), s.string(13) ?? "msm"))
        }
        return result
    }

    /// 与 path 相关的历史清理（同一路径、包含它、或在它下面）。
    public func history(for rawPath: String, in all: [(item: CleanupItemRecord, date: Date, source: String)]? = nil) throws -> [CleanupHistoryHit] {
        let path = PathUtil.normalize(rawPath)
        let items = try all ?? successfulItems()
        return items.compactMap { entry -> CleanupHistoryHit? in
            let relation: CleanupHistoryHit.Relation
            if entry.item.path == path {
                relation = .same
            } else if PathUtil.isAncestor(path, of: entry.item.path) {
                relation = .inside
            } else if PathUtil.isAncestor(entry.item.path, of: path) {
                relation = .contains
            } else {
                return nil
            }
            return CleanupHistoryHit(runID: entry.item.run, date: entry.date, source: entry.source, path: entry.item.path, removedBytes: entry.item.removedBytes, relation: relation)
        }
    }
}
