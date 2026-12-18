import Foundation

struct EventGap: Error {
    let root: String
    let reason: String
}

extension NodeFlags {
    static let pendingBatch = NodeFlags(rawValue: 1 << 6)
}

extension SessionStore {
    public func pendingCalibration(root: String) throws -> String? {
        var reason: String?
        try db.query("SELECT reason FROM scan_pending WHERE root = ?", [PathUtil.normalize(root)]) {
            reason = $0.string(0)
        }
        return reason
    }
}

extension ScanService {
    struct Stage {
        let node: Int64
        let anchor: UInt64
        var read: Int64 = 0
    }

    /// 在替换或清除待校准记录的同一事务内丢弃旧暂存树。
    func discardStage(root: String) throws {
        if let stage = try store.db.scalarInt("SELECT stage FROM scan_pending WHERE root = ?", [root]) {
            try cache.removeSubtree(id: stage)
        }
    }

    func markPending(root: String, reason: String) throws {
        try store.db.transaction {
            try discardStage(root: root)
            try store.db.run("INSERT OR REPLACE INTO scan_pending(root,reason,started_at) VALUES(?,?,?)",
                             [root, reason, Date().timeIntervalSince1970])
        }
    }

    /// 暂存树没有 scan_root 行，根名称为空，普通路径和带标志的目录查询均不可见。
    /// 每完成一棵子树便独立提交。崩溃或取消后从仍有 pendingBatch 标志的子树继续。
    func stageCalibration(path: String, info: FileStat.Info, uuid: String?, policy: String, options: ScanOptions,
                          progress: Progress, isCancelled: Cancelled) throws -> Stage {
        let db = store.db
        var saved: Stage?
        try db.query("""
        SELECT p.stage, p.anchor FROM scan_pending p JOIN node n ON n.id = p.stage
        WHERE p.root = ? AND p.policy = ? AND p.uuid IS ? AND p.device = ? AND n.ino = ?
        """, [path, policy, uuid, Int(info.device), info.inode]) {
            saved = Stage(node: $0.int64(0), anchor: UInt64(bitPattern: $0.int64(1)))
        }
        var stage: Stage
        if let saved {
            stage = saved
        } else {
            let anchor = FSEventsHistory.currentEventID
            var shallow = options
            shallow.shallow = true
            let top = try TreeScanner(options: shallow).scan(path: path, isCancelled: isCancelled)
            guard top.flags.isDisjoint(with: [.error, .denied]) else { throw MSMError("校准根目录不可读") }
            stage = try db.transaction {
                try discardStage(root: path)
                let id = try cache.insertRoot(path: "", scanned: top, device: info.device, uuid: uuid, eventID: anchor, staged: true)
                try db.run("UPDATE scan_pending SET stage=?, anchor=?, policy=?, uuid=?, device=? WHERE root=?",
                           [id, anchor, policy, uuid, Int(info.device), path])
                return Stage(node: id, anchor: anchor, read: 1)
            }
        }
        let batches = try cache.children(of: stage.node, limit: -1).filter {
            $0.nodeFlags.isDisjoint(with: [.skipped, .mountPoint])
        }
        var done = batches.filter { !$0.nodeFlags.contains(.pendingBatch) }.count
        for child in batches where child.nodeFlags.contains(.pendingBatch) {
            if isCancelled?() == true { throw ScanCancelled() }
            let target = PathUtil.join(path, child.name)
            progress?(ScanProgress(directories: stage.read, phase: "分批校准", step: done + 1, steps: batches.count, current: target))
            guard let stat = FileStat.lstat(target), stat.isDirectory else {
                // 分批校准期间该一级目录被删除或变为非目录：移除暂存节点，后续 replay 会核对最新状态。
                try cache.removeSubtree(id: child.id)
                done += 1
                continue
            }
            if stat.device != info.device {
                // 跨卷挂载点（例如 /dev 或外接卷）：标记 mountPoint 并清除 pendingBatch，不作废整次校准。
                try db.run("UPDATE node SET flags = ? WHERE id = ?", [NodeFlags.mountPoint.rawValue, child.id])
                done += 1
                continue
            }
            let scanned = try TreeScanner(options: options).scan(path: target, rootName: child.name,
                                                                progress: progress, isCancelled: isCancelled)
            try cache.replaceSubtree(id: child.id, with: scanned)
            stage.read += scanned.directoriesRead
            done += 1
        }
        return stage
    }

    /// 切换根节点、补查锚点之后的变化、清除缺口与写快照均属于同一个外层事务。
    func finishCalibration(_ stage: Stage, root: ScanRoot, uuid: String?, options: ScanOptions,
                           progress: Progress, isCancelled: Cancelled) throws -> ScanOutcome {
        let db = store.db
        guard stage.anchor > 0, uuid != nil,
              try db.scalarInt("SELECT count(*) FROM node WHERE parent = ? AND flags & ? != 0",
                               [stage.node, NodeFlags.pendingBatch.rawValue]) == 0 else {
            throw EventGap(root: root.path, reason: "校准未完成或无可靠事件记录")
        }
        try db.run("UPDATE node SET name = ? WHERE id = ?", [root.path, stage.node])
        try db.run("UPDATE scan_root SET node = ? WHERE path = ?", [stage.node, root.path])
        try cache.removeSubtree(id: root.node)
        var anchor = root
        anchor.node = stage.node
        anchor.eventID = stage.anchor
        progress?(ScanProgress(directories: stage.read, phase: "补查校准期间的变更"))
        var result = try incremental(root: anchor, scope: root.path, nodeID: stage.node, uuid: uuid,
                                     updateCursor: true, options: options, replay: true,
                                     progress: progress, isCancelled: isCancelled)
        guard result.deferred.isEmpty else { throw EventGap(root: root.path, reason: "校准仍有未处理目录") }
        try db.run("UPDATE scan_root SET full_scan_at = scan_at WHERE path = ?", [root.path])
        try db.run("DELETE FROM scan_pending WHERE root = ?", [root.path])
        if result.mode == .incremental {
            result.mode = .full
            result.reason = "事件缺口已分批全量校准，补查期间事件 \(result.eventCount ?? 0) 条"
        }
        result.directoriesRead += stage.read
        return result
    }
}
