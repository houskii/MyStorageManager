import Foundation

public struct CachedNode: Identifiable, Hashable, Sendable, Codable {
    public var id: Int64
    public var parent: Int64?
    public var name: String
    public var mtime: Int64
    public var ownBytes: Int64
    public var ownFiles: Int64
    public var totalBytes: Int64
    public var totalFiles: Int64
    public var totalDirs: Int64
    public var newest: Int64
    public var flags: Int64
    public var ino: Int64

    public var nodeFlags: NodeFlags { NodeFlags(rawValue: flags) }
}

public struct ScanRoot: Hashable, Sendable, Codable {
    public var path: String
    public var node: Int64
    public var device: Int32
    public var fseventsUUID: String?
    public var eventID: UInt64
    public var fullScanAt: Date?
    public var scanAt: Date?
}

/// SQLite 中的目录树缓存：节点只存 (parent, name)，路径按需拼接，
/// 增量更新时把大小变化沿父链传播，保证每个节点的 total_* 始终一致。
public final class TreeCache: @unchecked Sendable {
    let db: SQLiteDatabase

    public init(store: Store) { db = store.db }

    private static let nodeColumns = "id, parent, name, mtime, own_bytes, own_files, total_bytes, total_files, total_dirs, newest, flags, ino"

    private static func readNode(_ s: SQLiteStatement) -> CachedNode {
        CachedNode(
            id: s.int64(0), parent: s.optionalInt64(1), name: s.string(2) ?? "", mtime: s.int64(3),
            ownBytes: s.int64(4), ownFiles: s.int64(5), totalBytes: s.int64(6), totalFiles: s.int64(7),
            totalDirs: s.int64(8), newest: s.int64(9), flags: s.int64(10), ino: s.int64(11)
        )
    }

    // MARK: - 读取

    public func roots() throws -> [ScanRoot] {
        var result: [ScanRoot] = []
        try db.query("SELECT path, node, device, fsevents_uuid, event_id, full_scan_at, scan_at FROM scan_root ORDER BY path") { s in
            result.append(ScanRoot(
                path: s.string(0) ?? "", node: s.int64(1), device: Int32(truncatingIfNeeded: s.int64(2)),
                fseventsUUID: s.string(3), eventID: UInt64(bitPattern: s.int64(4)),
                fullScanAt: s.optionalDouble(5).map(Date.init(timeIntervalSince1970:)),
                scanAt: s.optionalDouble(6).map(Date.init(timeIntervalSince1970:))
            ))
        }
        return result
    }

    /// 包含 path 的最深扫描根。
    public func root(containing path: String) throws -> ScanRoot? {
        try roots().filter { PathUtil.isSameOrAncestor($0.path, of: path) }.max { $0.path.count < $1.path.count }
    }

    public func node(id: Int64) throws -> CachedNode? {
        var result: CachedNode?
        try db.query("SELECT \(Self.nodeColumns) FROM node WHERE id = ?", [id]) { result = Self.readNode($0) }
        return result
    }

    public func childID(of parent: Int64, named name: String) throws -> Int64? {
        try db.scalarInt("SELECT id FROM node WHERE parent = ? AND name = ?", [parent, name])
    }

    public func nodeID(for rawPath: String) throws -> Int64? {
        let path = PathUtil.normalize(rawPath)
        guard let root = try root(containing: path), let components = PathUtil.components(of: path, under: root.path) else { return nil }
        var current = root.node
        for component in components {
            guard let next = try childID(of: current, named: component) else { return nil }
            current = next
        }
        return current
    }

    public func node(path: String) throws -> CachedNode? {
        guard let id = try nodeID(for: path) else { return nil }
        return try node(id: id)
    }

    /// 最近的已缓存祖先（含自身）。
    public func nearestCachedAncestor(of rawPath: String) throws -> (id: Int64, path: String)? {
        let path = PathUtil.normalize(rawPath)
        guard let root = try root(containing: path), let components = PathUtil.components(of: path, under: root.path) else { return nil }
        var current = root.node
        var currentPath = root.path
        for component in components {
            guard let next = try childID(of: current, named: component) else { break }
            current = next
            currentPath = PathUtil.join(currentPath, component)
        }
        return (current, currentPath)
    }

    public func children(of id: Int64, limit: Int = 10_000) throws -> [CachedNode] {
        var result: [CachedNode] = []
        try db.query("SELECT \(Self.nodeColumns) FROM node WHERE parent = ? ORDER BY total_bytes DESC LIMIT ?", [id, limit]) {
            result.append(Self.readNode($0))
        }
        return result
    }

    public func bigFiles(of id: Int64) throws -> [BigFile] {
        var result: [BigFile] = []
        try db.query("SELECT name, bytes, mtime FROM bigfile WHERE dir = ? ORDER BY bytes DESC", [id]) { s in
            result.append(BigFile(name: s.string(0) ?? "", bytes: s.int64(1), modified: s.int64(2)))
        }
        return result
    }

    /// 从根到该节点的链（含两端）。
    public func lineage(of id: Int64) throws -> [CachedNode] {
        var chain: [CachedNode] = []
        var current: Int64? = id
        while let value = current, let node = try node(id: value) {
            chain.append(node)
            current = node.parent
        }
        return chain.reversed()
    }

    public func path(of id: Int64) throws -> String? {
        let chain = try lineage(of: id)
        guard let first = chain.first, first.parent == nil, !first.name.isEmpty else { return nil }
        return chain.dropFirst().reduce(first.name) { PathUtil.join($0, $1.name) }
    }

    /// 带标记位的节点（如 git 工作区根），返回 (id, path)。
    public func flaggedNodes(_ flag: NodeFlags, under rootPath: String? = nil) throws -> [(id: Int64, path: String, node: CachedNode)] {
        var ids: [Int64] = []
        try db.query("SELECT id FROM node WHERE flags != 0 AND (flags & ?) != 0", [flag.rawValue]) { ids.append($0.int64(0)) }
        var result: [(Int64, String, CachedNode)] = []
        for id in ids {
            guard let path = try path(of: id), let node = try node(id: id) else { continue }
            if let rootPath, !PathUtil.isSameOrAncestor(rootPath, of: path) { continue }
            result.append((id, path, node))
        }
        return result
    }

    /// 读一次很慢的目录（如一个目录平铺上百万个文件），增量扫描时据此节流。
    public func slowDirectories() throws -> [String: (readAt: Date, entries: Int64, seconds: Double)] {
        var result: [String: (Date, Int64, Double)] = [:]
        try db.query("SELECT path, read_at, entries, seconds FROM slow_dir") { s in
            result[s.string(0) ?? ""] = (Date(timeIntervalSince1970: s.double(1)), s.int64(2), s.double(3))
        }
        return result
    }

    func markSlowDirectory(_ path: String, entries: Int64, seconds: Double) throws {
        try db.run("INSERT OR REPLACE INTO slow_dir(path, read_at, entries, seconds, pending) VALUES(?, ?, ?, ?, 0)", [path, Date().timeIntervalSince1970, entries, seconds])
    }

    /// 本次增量沿用了缓存的超大目录：记下待刷新，节流窗口过后即使没有新事件也会重读。
    func markSlowDirectoryPending(_ path: String) throws {
        try db.run("UPDATE slow_dir SET pending = 1 WHERE path = ?", [path])
    }

    func pendingSlowDirectories() throws -> [(path: String, readAt: Date)] {
        var result: [(String, Date)] = []
        try db.query("SELECT path, read_at FROM slow_dir WHERE pending = 1") { s in
            result.append((s.string(0) ?? "", Date(timeIntervalSince1970: s.double(1))))
        }
        return result
    }

    // MARK: - 写入

    /// 新建扫描根并写入整棵树，返回根节点 id。
    func insertRoot(path: String, scanned: ScanNode, device: Int32, uuid: String?, eventID: UInt64, staged: Bool = false) throws -> Int64 {
        try db.scanWrite {
            try db.run("""
            INSERT INTO node(parent, name, mtime, own_bytes, own_files, total_bytes, total_files, total_dirs, newest, flags, ino)
            VALUES(NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [path, scanned.mtime, scanned.ownBytes, scanned.ownFiles, scanned.totalBytes, scanned.totalFiles, scanned.totalDirs, scanned.newest, scanned.flags.rawValue, scanned.ino])
            let rootID = db.lastInsertRowID
            try insertBigFiles(scanned.bigFiles, dir: rootID)
            try insertChildren(of: scanned, parentID: rootID)
            if staged { return rootID }
            let now = Date().timeIntervalSince1970
            try db.run("""
            INSERT INTO scan_root(path, node, device, fsevents_uuid, event_id, full_scan_at, scan_at) VALUES(?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET node = excluded.node, device = excluded.device, fsevents_uuid = excluded.fsevents_uuid,
              event_id = excluded.event_id, full_scan_at = excluded.full_scan_at, scan_at = excluded.scan_at
            """, [path, rootID, Int(device), uuid, eventID, now, now])
            return rootID
        }
    }

    func updateRootCursor(path: String, uuid: String?, eventID: UInt64, full: Bool) throws {
        let now = Date().timeIntervalSince1970
        if full {
            try db.run("UPDATE scan_root SET fsevents_uuid = ?, event_id = ?, full_scan_at = ?, scan_at = ? WHERE path = ?", [uuid, eventID, now, now, path])
        } else {
            try db.run("UPDATE scan_root SET fsevents_uuid = ?, event_id = ?, scan_at = ? WHERE path = ?", [uuid, eventID, now, path])
        }
    }

    func dropRootRecord(path: String) throws {
        if let stage = try db.scalarInt("SELECT stage FROM scan_pending WHERE root = ?", [path]) {
            try removeSubtree(id: stage)
        }
        try db.run("DELETE FROM scan_pending WHERE root = ?", [path])
        try db.run("DELETE FROM scan_policy WHERE root = ?", [path])
        try db.run("DELETE FROM scan_root WHERE path = ?", [path])
    }

    func setInode(id: Int64, ino: UInt64) throws {
        try db.run("UPDATE node SET ino = ? WHERE id = ?", [ino, id])
    }

    /// 删除扫描根（被更大的根吸收时使用）。
    func dropRoot(_ root: ScanRoot) throws {
        try db.scanWrite {
            try deleteDescendants(of: root.node)
            try db.run("DELETE FROM bigfile WHERE dir = ?", [root.node])
            try db.run("DELETE FROM node WHERE id = ?", [root.node])
            try dropRootRecord(path: root.path)
        }
    }

    /// 用新扫描结果替换某个已有节点的整棵子树，并把差值传播给祖先。
    func replaceSubtree(id: Int64, with scanned: ScanNode) throws {
        try db.scanWrite {
            guard let old = try node(id: id) else { return }
            try deleteDescendants(of: id)
            try db.run("DELETE FROM bigfile WHERE dir = ?", [id])
            try db.run("""
            UPDATE node SET mtime = ?, own_bytes = ?, own_files = ?, total_bytes = ?, total_files = ?, total_dirs = ?, newest = ?, flags = ?, ino = ?
            WHERE id = ?
            """, [scanned.mtime, scanned.ownBytes, scanned.ownFiles, scanned.totalBytes, scanned.totalFiles, scanned.totalDirs, scanned.newest, scanned.flags.rawValue, scanned.ino, id])
            try insertBigFiles(scanned.bigFiles, dir: id)
            try insertChildren(of: scanned, parentID: id)
            if let parent = old.parent {
                try propagate(
                    from: parent,
                    bytes: scanned.totalBytes - old.totalBytes,
                    files: scanned.totalFiles - old.totalFiles,
                    dirs: scanned.totalDirs - old.totalDirs,
                    newest: scanned.newest
                )
            }
        }
    }

    /// 在 parent 下新增一棵子树（增量扫描发现新目录时）。
    func addSubtree(parent: Int64, scanned: ScanNode) throws {
        try db.scanWrite {
            try db.run("""
            INSERT INTO node(parent, name, mtime, own_bytes, own_files, total_bytes, total_files, total_dirs, newest, flags, ino)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [parent, scanned.name, scanned.mtime, scanned.ownBytes, scanned.ownFiles, scanned.totalBytes, scanned.totalFiles, scanned.totalDirs, scanned.newest, scanned.flags.rawValue, scanned.ino])
            let id = db.lastInsertRowID
            try insertBigFiles(scanned.bigFiles, dir: id)
            try insertChildren(of: scanned, parentID: id)
            try propagate(from: parent, bytes: scanned.totalBytes, files: scanned.totalFiles, dirs: scanned.totalDirs + 1, newest: scanned.newest)
        }
    }

    /// 删除节点及其子树，并从祖先中扣除。
    public func removeSubtree(id: Int64) throws {
        try db.scanWrite {
            guard let old = try node(id: id) else { return }
            try deleteDescendants(of: id)
            try db.run("DELETE FROM bigfile WHERE dir = ?", [id])
            try db.run("DELETE FROM node WHERE id = ?", [id])
            if let parent = old.parent {
                try propagate(from: parent, bytes: -old.totalBytes, files: -old.totalFiles, dirs: -(old.totalDirs + 1), newest: 0)
            } else {
                // 扫描根本身被删掉：同时移除根记录，否则之后的扫描会一直找不到节点。
                if try db.scalarInt("SELECT 1 FROM scan_root WHERE node = ?", [id]) == 1 {
                    try dropRootRecord(path: old.name)
                }
            }
        }
    }

    /// 删除单个文件（文件不是 node）：从父目录的直属文件里扣掉，删除 bigfile 行，并沿父链回写。
    public func removeFile(path rawPath: String, bytes: Int64) throws {
        let path = PathUtil.normalize(rawPath)
        let parentPath = PathUtil.parent(path)
        guard let parentID = try nodeID(for: parentPath), let parentNode = try node(id: parentID) else { return }
        let name = PathUtil.lastComponent(path)
        try db.scanWrite {
            try db.run("DELETE FROM bigfile WHERE dir = ? AND name = ?", [parentID, name])
            let deducted = max(0, min(bytes, parentNode.ownBytes))
            try db.run("UPDATE node SET own_bytes = own_bytes - ?, own_files = MAX(0, own_files - 1) WHERE id = ?", [deducted, parentID])
            try propagate(from: parentID, bytes: -deducted, files: -1, dirs: 0, newest: 0)
        }
    }

    /// 只更新目录自身的直接文件部分（增量重读目录时）。
    func updateOwn(id: Int64, mtime: Int64, ownBytes: Int64, ownFiles: Int64, newestOwn: Int64, flags: NodeFlags, bigFiles: [BigFile]) throws {
        try db.scanWrite {
            guard let old = try node(id: id) else { return }
            let deltaBytes = ownBytes - old.ownBytes
            let deltaFiles = ownFiles - old.ownFiles
            let newest = max(old.newest, newestOwn, mtime)
            // 只替换 git 相关的位，保留其他由父目录决定的标记（如 skipped）。
            let gitMask = NodeFlags.gitRoot.rawValue | NodeFlags.gitLink.rawValue | NodeFlags.denied.rawValue | NodeFlags.error.rawValue
            let newFlags = (old.flags & ~gitMask) | flags.rawValue
            try db.run("""
            UPDATE node SET mtime = ?, own_bytes = ?, own_files = ?, total_bytes = total_bytes + ?, total_files = total_files + ?, newest = ?, flags = ?
            WHERE id = ?
            """, [mtime, ownBytes, ownFiles, deltaBytes, deltaFiles, newest, newFlags, id])
            try db.run("DELETE FROM bigfile WHERE dir = ?", [id])
            try insertBigFiles(bigFiles, dir: id)
            if let parent = old.parent {
                try propagate(from: parent, bytes: deltaBytes, files: deltaFiles, dirs: 0, newest: newest)
            }
        }
    }

    // MARK: - 内部

    private func propagate(from start: Int64, bytes: Int64, files: Int64, dirs: Int64, newest: Int64) throws {
        var current: Int64? = start
        while let id = current {
            try db.run("""
            UPDATE node SET total_bytes = total_bytes + ?, total_files = total_files + ?, total_dirs = total_dirs + ?,
              newest = MAX(newest, ?) WHERE id = ?
            """, [bytes, files, dirs, newest, id])
            current = try db.scalarInt("SELECT parent FROM node WHERE id = ?", [id])
        }
    }

    private func deleteDescendants(of id: Int64) throws {
        try db.run("""
        WITH RECURSIVE sub(id) AS (SELECT id FROM node WHERE parent = ?1 UNION ALL SELECT n.id FROM node n JOIN sub ON n.parent = sub.id)
        DELETE FROM bigfile WHERE dir IN sub
        """, [id])
        try db.run("""
        WITH RECURSIVE sub(id) AS (SELECT id FROM node WHERE parent = ?1 UNION ALL SELECT n.id FROM node n JOIN sub ON n.parent = sub.id)
        DELETE FROM node WHERE id IN sub
        """, [id])
    }

    private func insertBigFiles(_ files: [BigFile], dir: Int64) throws {
        guard !files.isEmpty else { return }
        let statement = try db.cached("INSERT OR REPLACE INTO bigfile(dir, name, bytes, mtime) VALUES(?, ?, ?, ?)")
        for file in files {
            try statement.run([dir, file.name, file.bytes, file.modified])
        }
    }

    private func insertChildren(of scanned: ScanNode, parentID: Int64) throws {
        let statement = try db.cached("""
        INSERT INTO node(parent, name, mtime, own_bytes, own_files, total_bytes, total_files, total_dirs, newest, flags, ino)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """)
        var stack: [(ScanNode, Int64)] = scanned.children.map { ($0, parentID) }
        while let (node, parent) = stack.popLast() {
            try statement.run([parent, node.name, node.mtime, node.ownBytes, node.ownFiles, node.totalBytes, node.totalFiles, node.totalDirs, node.newest, node.flags.rawValue, node.ino])
            let id = db.lastInsertRowID
            try insertBigFiles(node.bigFiles, dir: id)
            for child in node.children { stack.append((child, id)) }
        }
    }
}
