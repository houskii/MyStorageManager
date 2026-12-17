import Foundation

extension SessionStore {
    /// 各项互斥，可以直接相加。除写入日志以外的各项之和是 SQLite 逻辑主库大小，
    /// 包含尚未从 WAL 写回主文件的页面。日志使用当前文件长度。
    public func storageUsage() throws -> [String: Int64] {
        try db.sync {
            var sizes: [String: Int64] = [
                "目录与大文件缓存": 0, "快照数据": 0, "共享路径与索引": 0, "清理记录": 0,
                "空闲页": 0, "其他": 0, "写入日志": 0
            ]
            let page = try db.scalarInt("PRAGMA page_size") ?? 0
            let total = try db.scalarInt("PRAGMA page_count") ?? 0
            sizes["空闲页"] = (try db.scalarInt("PRAGMA freelist_count") ?? 0) * page
            if try db.scalarInt("SELECT count(*) FROM pragma_module_list WHERE name='dbstat'") == 1 {
                try db.query("""
                SELECT s.tbl_name, SUM(d.pgsize) FROM dbstat d LEFT JOIN sqlite_master s ON s.name=d.name
                GROUP BY s.tbl_name
                """) { row in
                    let category: String
                    switch row.string(0) {
                    case "node", "bigfile", "scan_root", "slow_dir", "scan_policy", "scan_pending": category = "目录与大文件缓存"
                    case "snapshot", "session", "snapshot_index", "snapshot_version": category = "快照数据"
                    case "spath": category = "共享路径与索引"
                    case "cleanup_run", "cleanup_item": category = "清理记录"
                    default: return
                    }
                    sizes[category, default: 0] += row.int64(1)
                }
            }
            sizes["其他"] = max(0, total * page - sizes.values.reduce(0, +))
            let attrs = try? FileManager.default.attributesOfItem(atPath: databasePath + "-wal")
            sizes["写入日志"] = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            return sizes
        }
    }
}
