import Foundation

/// 文件按磁盘实际分配的块计量。表和索引按 SQLite 逻辑页计量，不能与文件占用相加。
public struct StorageUsageReport: Sendable {
    public enum Category: String, CaseIterable, Sendable {
        case snapshot = "快照数据"
        case paths = "共享路径与索引"
        case cache = "目录与大文件缓存"
        case cleanup = "清理记录"
        case free = "空闲页"
        case other = "其他"
    }

    public let snapshotCount: Int64
    public let mainBytes: Int64?
    public let logBytes: Int64?
    public let sharedMemoryBytes: Int64?
    public let logicalBytes: Int64
    public let pageBytes: [Category: Int64]

    public var diskBytes: Int64? {
        guard let mainBytes, let logBytes, let sharedMemoryBytes else { return nil }
        return mainBytes + logBytes + sharedMemoryBytes
    }

    public var snapshotBytes: Int64? {
        guard let data = pageBytes[.snapshot], let paths = pageBytes[.paths] else { return nil }
        return data + paths
    }
}

extension SessionStore {
    private typealias Category = StorageUsageReport.Category

    /// 保持原有接口的口径，写入日志为文件长度，无法测量的项目缺省。
    public func storageUsage() throws -> [String: Int64] {
        let pages = try storageUsageReport().pageBytes
        var sizes = Dictionary(uniqueKeysWithValues: pages.map { ($0.key.rawValue, $0.value) })
        sizes["写入日志"] = fileUsage(suffix: "-wal")?.length
        return sizes
    }

    public func storageUsageReport() throws -> StorageUsageReport {
        try db.sync {
            // 用同一读事务统计全部扫描根，避免其他连接写入时页数和分类错位。
            try db.execute("SAVEPOINT storage_usage")
            defer { try? db.execute("RELEASE storage_usage") }
            guard let count = try db.scalarInt("SELECT count(*) FROM session"),
                  let page = try db.scalarInt("PRAGMA page_size"),
                  let total = try db.scalarInt("PRAGMA page_count"),
                  let free = try db.scalarInt("PRAGMA freelist_count") else {
                throw MSMError("无法读取快照数量或数据库大小")
            }
            let logical = page * total
            var sizes: [Category: Int64] = [.free: free * page]
            // 有些 SQLite 构建没有 dbstat。保留实测的文件大小和份数，避免把未知的表全算作「其他」。
            if let tables = try? tableUsage() {
                let other = logical - free * page - tables.values.reduce(0, +)
                if other >= 0 {
                    sizes.merge(tables) { _, new in new }
                    sizes[.other] = other
                }
            }
            return StorageUsageReport(
                snapshotCount: count,
                mainBytes: fileUsage(suffix: "")?.allocated,
                logBytes: fileUsage(suffix: "-wal")?.allocated,
                sharedMemoryBytes: fileUsage(suffix: "-shm")?.allocated,
                logicalBytes: logical, pageBytes: sizes
            )
        }
    }

    private func tableUsage() throws -> [Category: Int64]? {
        var sizes: [Category: Int64] = [:]
        // dbstat 每棵树只返回一行，索引随所属表归类，spath 及其唯一索引只计一次。
        try db.query("""
        SELECT s.tbl_name, SUM(d.pgsize) FROM dbstat d JOIN sqlite_master s ON s.name = d.name
        WHERE d.aggregate = TRUE GROUP BY s.tbl_name
        """) { row in
            let category: Category
            switch row.string(0) {
            case "node", "bigfile", "scan_root", "slow_dir", "scan_policy", "scan_pending": category = .cache
            case "snapshot", "session", "snapshot_index", "snapshot_version": category = .snapshot
            case "spath": category = .paths
            case "cleanup_run", "cleanup_item": category = .cleanup
            default: return
            }
            sizes[category, default: 0] += row.int64(1)
        }
        let required: [Category] = [.snapshot, .paths, .cache, .cleanup]
        return required.allSatisfy { sizes[$0] != nil } ? sizes : nil
    }

    private func fileUsage(suffix: String) -> (allocated: Int64, length: Int64)? {
        var info = stat()
        guard stat(databasePath + suffix, &info) == 0 else {
            // SQLite 可以移除日志和共享内存文件。读失败与确实不存在要区分。
            return !suffix.isEmpty && errno == ENOENT ? (0, 0) : nil
        }
        return (Int64(info.st_blocks) * 512, info.st_size)
    }
}
