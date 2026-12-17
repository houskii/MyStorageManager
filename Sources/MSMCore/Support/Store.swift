import Foundation
import SQLite3

/// 唯一的本地数据库：目录树缓存、扫描快照、清理记录都在这里。
public final class Store: @unchecked Sendable {
    public let db: SQLiteDatabase
    public let paths: AppPaths

    public init(paths: AppPaths = AppPaths()) throws {
        try paths.ensureExists()
        self.paths = paths
        db = try SQLiteDatabase(path: paths.database)
        try migrate()
    }

    private func migrate() throws {
        try db.execute("""
        CREATE TABLE IF NOT EXISTS node(
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          parent INTEGER,
          name TEXT NOT NULL,
          mtime INTEGER NOT NULL DEFAULT 0,
          own_bytes INTEGER NOT NULL DEFAULT 0,
          own_files INTEGER NOT NULL DEFAULT 0,
          total_bytes INTEGER NOT NULL DEFAULT 0,
          total_files INTEGER NOT NULL DEFAULT 0,
          total_dirs INTEGER NOT NULL DEFAULT 0,
          newest INTEGER NOT NULL DEFAULT 0,
          flags INTEGER NOT NULL DEFAULT 0,
          ino INTEGER NOT NULL DEFAULT 0
        );
        CREATE UNIQUE INDEX IF NOT EXISTS node_child ON node(parent, name);
        CREATE INDEX IF NOT EXISTS node_flagged ON node(flags) WHERE flags != 0;

        CREATE TABLE IF NOT EXISTS bigfile(
          dir INTEGER NOT NULL,
          name TEXT NOT NULL,
          bytes INTEGER NOT NULL,
          mtime INTEGER NOT NULL,
          PRIMARY KEY(dir, name)
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS scan_root(
          path TEXT PRIMARY KEY,
          node INTEGER NOT NULL,
          device INTEGER NOT NULL,
          fsevents_uuid TEXT,
          event_id INTEGER NOT NULL DEFAULT 0,
          full_scan_at REAL,
          scan_at REAL
        );

        CREATE TABLE IF NOT EXISTS slow_dir(
          path TEXT PRIMARY KEY,
          read_at REAL NOT NULL,
          entries INTEGER NOT NULL,
          seconds REAL NOT NULL,
          pending INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS session(
          id INTEGER PRIMARY KEY,
          root TEXT NOT NULL,
          started_at REAL NOT NULL,
          finished_at REAL NOT NULL,
          mode TEXT NOT NULL,
          volume_total INTEGER NOT NULL DEFAULT 0,
          volume_free INTEGER NOT NULL DEFAULT 0,
          total_bytes INTEGER NOT NULL DEFAULT 0,
          total_files INTEGER NOT NULL DEFAULT 0,
          dirs_read INTEGER NOT NULL DEFAULT 0,
          note TEXT
        );
        CREATE INDEX IF NOT EXISTS session_root ON session(root, finished_at);

        CREATE TABLE IF NOT EXISTS spath(
          id INTEGER PRIMARY KEY,
          path TEXT NOT NULL UNIQUE
        );

        CREATE TABLE IF NOT EXISTS snapshot(
          session INTEGER NOT NULL,
          path INTEGER NOT NULL,
          depth INTEGER NOT NULL,
          bytes INTEGER NOT NULL,
          files INTEGER NOT NULL,
          flags INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(session, path)
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS scan_pending(
          root TEXT PRIMARY KEY,
          reason TEXT NOT NULL,
          started_at REAL NOT NULL,
          stage INTEGER,
          anchor INTEGER,
          policy TEXT,
          uuid TEXT,
          device INTEGER
        ) WITHOUT ROWID;

        CREATE TABLE IF NOT EXISTS scan_policy(
          root TEXT PRIMARY KEY,
          policy TEXT NOT NULL
        ) WITHOUT ROWID;

        -- 旧快照没有 index 行，绝不能用当前缓存补齐其文件。
        CREATE TABLE IF NOT EXISTS snapshot_index(
          session INTEGER PRIMARY KEY,
          root INTEGER NOT NULL,
          directory_min INTEGER NOT NULL,
          file_min INTEGER NOT NULL,
          full_paths TEXT NOT NULL,
          volume_uuid TEXT
        );
        CREATE INDEX IF NOT EXISTS snapshot_by_root ON snapshot_index(root, session);

        -- 同一根下的半开区间 [first, stop)。stop 是删除或下一版的标记。
        CREATE TABLE IF NOT EXISTS snapshot_version(
          root INTEGER NOT NULL,
          path INTEGER NOT NULL,
          first INTEGER NOT NULL,
          stop INTEGER,
          kind INTEGER NOT NULL,
          depth INTEGER NOT NULL,
          bytes INTEGER NOT NULL,
          files INTEGER NOT NULL,
          PRIMARY KEY(root, path, first)
        ) WITHOUT ROWID;
        CREATE UNIQUE INDEX IF NOT EXISTS snapshot_current ON snapshot_version(root, path) WHERE stop IS NULL;

        CREATE TABLE IF NOT EXISTS cleanup_run(
          id INTEGER PRIMARY KEY,
          started_at REAL NOT NULL,
          finished_at REAL,
          title TEXT NOT NULL,
          source TEXT NOT NULL DEFAULT 'msm',
          deletion_mode TEXT NOT NULL,
          volume_free_before INTEGER NOT NULL DEFAULT 0,
          volume_free_after INTEGER NOT NULL DEFAULT 0,
          estimated_bytes INTEGER NOT NULL DEFAULT 0,
          measured_before INTEGER NOT NULL DEFAULT 0,
          measured_after INTEGER NOT NULL DEFAULT 0,
          succeeded INTEGER NOT NULL DEFAULT 0,
          failed INTEGER NOT NULL DEFAULT 0,
          skipped INTEGER NOT NULL DEFAULT 0,
          session_before INTEGER,
          session_after INTEGER,
          external_id TEXT UNIQUE
        );

        CREATE TABLE IF NOT EXISTS cleanup_item(
          run INTEGER NOT NULL,
          seq INTEGER NOT NULL,
          path TEXT NOT NULL,
          rule_id TEXT,
          kind TEXT NOT NULL,
          action TEXT NOT NULL,
          bytes_before INTEGER NOT NULL DEFAULT 0,
          bytes_after INTEGER NOT NULL DEFAULT 0,
          status TEXT NOT NULL,
          message TEXT,
          detail TEXT,
          PRIMARY KEY(run, seq)
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS cleanup_item_path ON cleanup_item(path);
        """)
        // 早期版本的库缺少这些列。
        try addColumnIfMissing(table: "node", column: "ino", definition: "INTEGER NOT NULL DEFAULT 0")
        try addColumnIfMissing(table: "slow_dir", column: "pending", definition: "INTEGER NOT NULL DEFAULT 0")
        if try addColumnIfMissing(table: "snapshot", column: "flags", definition: "INTEGER NOT NULL DEFAULT 0") {
            // 旧库没有记下哪些目录是因为权限被跳过的。用当前缓存给每个扫描根的最新一次快照补上，
            // 这样升级后的第一份对比不会把没扫到的目录当成忽然消失。
            try backfillSkippedSnapshotEntries()
        }
    }

    @discardableResult
    private func addColumnIfMissing(table: String, column: String, definition: String) throws -> Bool {
        var exists = false
        try db.query("SELECT name FROM pragma_table_info('\(table)')") { s in
            if s.string(0) == column { exists = true }
        }
        guard !exists else { return false }
        try db.execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
        return true
    }

    /// 给每个扫描根最新的一次 session 补记缓存里的跳过目录（大小 0 也写）。
    private func backfillSkippedSnapshotEntries() throws {
        var latest: [(root: String, session: Int64)] = []
        try db.query("""
        SELECT r.path, s.id FROM scan_root r JOIN session s ON s.id =
          (SELECT id FROM session WHERE root = r.path ORDER BY finished_at DESC LIMIT 1)
        """) { s in
            latest.append((s.string(0) ?? "", s.int64(1)))
        }
        guard !latest.isEmpty else { return }
        let cache = TreeCache(store: self)
        try db.transaction {
            let pathStatement = try db.cached("INSERT INTO spath(path) VALUES(?) ON CONFLICT(path) DO UPDATE SET path = excluded.path RETURNING id")
            for item in latest {
                let skipped = (try? cache.flaggedNodes(.skipped, under: item.root)) ?? []
                for node in skipped {
                    guard node.path != "/System/Volumes", !node.node.nodeFlags.contains(.mountPoint) else { continue }
                    try pathStatement.bind([node.path])
                    guard try pathStatement.step() else { continue }
                    let pathID = pathStatement.int64(0)
                    while try pathStatement.step() {}
                    let depth = node.path == "/" ? 0 : node.path.split(separator: "/").count
                    try db.run("""
                    INSERT INTO snapshot(session, path, depth, bytes, files, flags) VALUES(?, ?, ?, ?, ?, ?)
                    ON CONFLICT(session, path) DO UPDATE SET flags = excluded.flags
                    """, [item.session, pathID, depth, node.node.totalBytes, node.node.totalFiles, NodeFlags.skipped.rawValue])
                }
            }
        }
    }
}

extension SQLiteDatabase {
    /// 缓存和快照也会由清理模块单独写入。扫描期间加入外层事务，任何错误均向外抛出。
    func scanWrite<T>(_ body: () throws -> T) throws -> T {
        try sync {
            if sqlite3_get_autocommit(handle) == 0 { return try body() }
            return try transaction(body)
        }
    }
}
