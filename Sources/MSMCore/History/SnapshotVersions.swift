import Foundation

public struct SnapshotCoverage: Codable, Sendable {
    public let directoryMinBytes: Int64
    public let fileMinBytes: Int64
    public let fullIndexPaths: [String]
    public let volumeUUID: String?
}

extension SessionStore {
    /// nil 表示旧快照，没有采集文件历史。
    public func coverage(of sessionID: Int64) throws -> SnapshotCoverage? {
        var result: SnapshotCoverage?
        try db.query("SELECT directory_min, file_min, full_paths, volume_uuid FROM snapshot_index WHERE session = ?", [sessionID]) {
            let paths = try JSONDecoder().decode([String].self, from: Data(($0.string(2) ?? "").utf8))
            result = SnapshotCoverage(directoryMinBytes: $0.int64(0), fileMinBytes: $0.int64(1),
                                      fullIndexPaths: paths, volumeUUID: $0.string(3))
        }
        return result
    }

    public func fileEntries(of sessionID: Int64) throws -> [String: SnapshotEntry] {
        try versionEntries(sessionID, files: true)
    }

    func versionEntries(_ sessionID: Int64, files: Bool) throws -> [String: SnapshotEntry] {
        var result: [String: SnapshotEntry] = [:]
        try db.query("""
        SELECT p.path, v.depth, v.bytes, v.files
        FROM snapshot_index i JOIN snapshot_version v ON v.root = i.root JOIN spath p ON p.id = v.path
        WHERE i.session = ? AND v.kind = ? AND v.first <= i.session AND (v.stop IS NULL OR v.stop > i.session)
        """, [sessionID, files]) { row in
            guard let path = row.string(0) else { return }
            result[path] = SnapshotEntry(path: path, depth: row.int(1), bytes: row.int64(2), files: row.int64(3))
        }
        return result
    }

    /// 在同一事务里先准备目录，再从大文件所在目录向上找祖先，避免按目录阈值漏掉深层文件。
    func writeVersions(session: Int64, root: String, nodeID: Int64, cache: TreeCache, minBytes: Int64,
                       fileMin: Int64, fullPaths: [String], uuid: String?) throws {
        try db.execute("""
        CREATE TEMP TABLE IF NOT EXISTS capture(
          path TEXT PRIMARY KEY, kind INTEGER, depth INTEGER, bytes INTEGER, files INTEGER, flags INTEGER
        ) WITHOUT ROWID;
        DELETE FROM capture;
        """)
        let insert = try db.cached("INSERT OR REPLACE INTO capture VALUES(?, 0, ?, ?, ?, ?)")
        let unavailable: NodeFlags = [.denied, .error, .skipped, .mountPoint]
        guard let rootNode = try cache.node(id: nodeID) else { throw MSMError("扫描根已失效") }
        var stack = [(rootNode, root, 0)]
        while let (node, path, depth) = stack.popLast() {
            guard node.nodeFlags.isDisjoint(with: unavailable) else { continue }
            try insert.run([path, depth, node.totalBytes, node.totalFiles, 0])
            let limit = depth < 2 ? 1_000_000 : minBytes
            for child in try cache.children(of: node.id, limit: -1) {
                let childPath = PathUtil.join(path, child.name)
                if child.totalBytes >= limit || fullPaths.contains(where: {
                    PathUtil.isSameOrAncestor($0, of: childPath) || PathUtil.isAncestor(childPath, of: $0)
                }) {
                    stack.append((child, childPath, depth + 1))
                }
            }
        }
        // 覆盖缺口独立保存，包含阈值以下的目录。兼容旧 snapshot 表的 flags 迁移。
        for item in try cache.flaggedNodes(unavailable, under: root) where item.path != "/System/Volumes" {
            let depth = PathUtil.components(of: item.path, under: root)?.count ?? 0
            try insert.run([item.path, depth, item.node.totalBytes, item.node.totalFiles,
                            item.node.flags | NodeFlags.skipped.rawValue])
        }
        try db.run("""
        WITH RECURSIVE ancestors(id) AS (
          SELECT DISTINCT dir FROM bigfile
          UNION SELECT n.parent FROM node n JOIN ancestors a ON n.id = a.id WHERE n.parent IS NOT NULL
        ), dirs(id, prefix, depth) AS (
          SELECT ?1, ?2, 0
          UNION ALL
          SELECT n.id, d.prefix || n.name || '/', d.depth + 1
          FROM dirs d JOIN node n ON n.parent = d.id JOIN ancestors a ON a.id = n.id
          WHERE (n.flags & ?3) = 0
        )
        INSERT INTO capture SELECT d.prefix || b.name, 1, d.depth + 1, b.bytes, 1, 0
        FROM dirs d JOIN bigfile b ON b.dir = d.id
        """, [nodeID, root == "/" ? root : root + "/", unavailable.rawValue])
        try db.execute("INSERT OR IGNORE INTO spath(path) SELECT path FROM capture")
        guard let rootID = try db.scalarInt("SELECT id FROM spath WHERE path = ?", [root]) else {
            throw MSMError("缺少快照根路径")
        }
        let encoded = String(decoding: try JSONEncoder().encode(fullPaths), as: UTF8.self)
        try db.run("INSERT INTO snapshot_index VALUES(?, ?, ?, ?, ?, ?)", [session, rootID, minBytes, fileMin, encoded, uuid])
        try db.run("""
        INSERT INTO snapshot(session,path,depth,bytes,files,flags)
        SELECT ?, p.id,c.depth,c.bytes,c.files,c.flags FROM capture c JOIN spath p ON p.path=c.path WHERE c.flags != 0
        """, [session])
        try db.run("""
        UPDATE snapshot_version AS v SET stop = ? WHERE root = ? AND stop IS NULL AND NOT EXISTS (
          SELECT 1 FROM spath p JOIN capture c ON c.path = p.path WHERE p.id = v.path AND c.flags = 0
          AND c.kind = v.kind AND c.bytes = v.bytes AND c.files = v.files AND c.depth = v.depth
        )
        """, [session, rootID])
        try db.run("""
        INSERT INTO snapshot_version(root,path,first,kind,depth,bytes,files)
        SELECT ?1,p.id,?2,c.kind,c.depth,c.bytes,c.files FROM capture c JOIN spath p ON p.path = c.path
        WHERE c.flags = 0 AND NOT EXISTS (
          SELECT 1 FROM snapshot_version v WHERE v.root = ?1 AND v.path = p.id AND v.stop IS NULL
        )
        """, [rootID, session])
        try db.execute("DELETE FROM capture")
    }

    /// 删除前把仍有读者的版本边界移到下一份快照。删掉最后一份时重新打开上一版，
    /// 使 SQLite 再次分配该 session ID 也不会串入已经删除的内容。
    func rebaseVersions(removing id: Int64) throws {
        guard let root = try db.scalarInt("SELECT root FROM snapshot_index WHERE session = ?", [id]) else { return }
        let next = try db.scalarInt("SELECT min(session) FROM snapshot_index WHERE root = ? AND session > ?", [root, id])
        if let next {
            try db.run("DELETE FROM snapshot_version WHERE root = ? AND first = ? AND stop = ?", [root, id, next])
            try db.run("UPDATE snapshot_version SET first = ? WHERE root = ? AND first = ?", [next, root, id])
        } else {
            try db.run("DELETE FROM snapshot_version WHERE root = ? AND first = ?", [root, id])
        }
        try db.run("UPDATE snapshot_version SET stop = ? WHERE root = ? AND stop = ?", [next, root, id])
        try db.run("DELETE FROM snapshot_index WHERE session = ?", [id])
    }
}
