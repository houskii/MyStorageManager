import Foundation

private struct QuerySnapshot {
    let session: ScanSession
    let coverage: SnapshotCoverage?
    let dirs: [String: SnapshotEntry]
    let files: [String: SnapshotEntry]
    let skipped: Set<String>

    init(_ session: ScanSession, store: SessionStore) throws {
        self.session = session
        coverage = try store.coverage(of: session.id)
        dirs = try store.entries(of: session.id)
        files = try store.fileEntries(of: session.id)
        skipped = Set(dirs.values.lazy.filter(\.skipped).map(\.path))
    }

    func fullyIndexed(_ path: String) -> Bool {
        coverage?.fullIndexPaths.contains { PathUtil.isSameOrAncestor($0, of: path) } == true
    }

    func blocked(_ path: String) -> Bool {
        guard !skipped.isEmpty else { return false }
        var current = path
        while !skipped.contains(current) {
            if current == session.root || current == "/" { return false }
            current = PathUtil.parent(current)
        }
        return true
    }

    func bytes(_ path: String, type: String) -> Int64? {
        if blocked(path) { return nil }
        if let entry = (type == "file" ? files : dirs)[path] { return entry.bytes }
        // 未收录可能仅仅是低于阈值。只有完整索引能证明不存在。
        return fullyIndexed(path) ? 0 : nil
    }

    func annotate(_ result: inout QueryResult, path: String, prefix: String = "") {
        if !fullyIndexed(path) { result.warnings.insert("below_threshold") }
        if blocked(path) || skipped.contains(where: { PathUtil.isAncestor(path, of: $0) }) {
            result.warnings.insert("skipped_or_denied")
        }
        guard let coverage else {
            result.warnings.insert("no_file_index")
            return
        }
        let full = fullyIndexed(path)
        let fileMin = full ? 0 : coverage.fileMinBytes
        let dirMin = full ? 0 : coverage.directoryMinBytes
        result.metadata[prefix.isEmpty ? "fileMinBytes" : "fromFileMinBytes"] = fileMin
        result.metadata[prefix.isEmpty ? "directoryMinBytes" : "fromDirectoryMinBytes"] = dirMin
        if !full {
            result.header.append("#\(session.id) 文件阈值 \(Format.bytes(fileMin))，深层目录阈值 \(Format.bytes(dirMin))")
        }
    }
}

extension QueryOptions {
    private func select(_ store: SessionStore, path: String) throws -> (ScanSession?, ScanSession) {
        let sessions = try store.sessions(limit: -1).filter { PathUtil.isSameOrAncestor($0.root, of: path) }
        func exact(_ point: QueryPoint?) throws -> ScanSession? {
            guard case .id(let id) = point else { return nil }
            guard let hit = sessions.first(where: { $0.id == id }) else {
                throw SnapshotQueryError.unavailable("没有覆盖 \(path) 的快照 #\(id)")
            }
            return hit
        }
        let first = try exact(start), last = try exact(end)
        if let first, let last, first.root != last.root { throw SnapshotQueryError.invalid("起止快照的扫描根不同") }
        let candidates = sessions.filter { session in
            if case .time(let date) = end { return session.finishedAt <= date }
            return true
        }
        let root = last?.root ?? first?.root ?? candidates.max(by: { $0.root.count < $1.root.count })?.root
        guard let to = last ?? candidates.first(where: { $0.root == root }) else {
            throw SnapshotQueryError.unavailable("没有符合条件的快照：\(path)")
        }
        guard command == "diff" else { return (nil, to) }
        let volume = try store.coverage(of: to.id)?.volumeUUID
        for candidate in first.map({ [$0] }) ?? sessions where candidate.root == to.root {
            if case .time(let date) = start, candidate.finishedAt > date { continue }
            if start == nil && candidate.finishedAt >= to.finishedAt { continue }
            if let volume, let other = try store.coverage(of: candidate.id)?.volumeUUID, other != volume {
                if first != nil { throw SnapshotQueryError.invalid("起止快照不在同一卷") }
                continue
            }
            guard candidate.finishedAt < to.finishedAt else { throw SnapshotQueryError.invalid("起点必须早于终点") }
            return (candidate, to)
        }
        return (nil, to)
    }

    func snapshots(_ engine: Engine) throws -> String {
        let path = PathUtil.normalize(target ?? ".")
        let store = engine.sessions
        let (from, to) = try select(store, path: path)
        let after = try QuerySnapshot(to, store: store)
        var result = QueryResult()
        result.dates.formatOptions.insert(.withFractionalSeconds)
        let at = result.dates.string(from: to.finishedAt)
        let total = command == "ls" && after.dirs[path] == nil ? nil : after.bytes(path, type: "dir")
        result.metadata = ["path": path, "root": to.root, "availableBytes": to.volumeFree, "totalBytes": nullable(total)]
        result.header = ["\(path) · #\(to.id) \(at) · 占用 \(total.map(Format.bytes) ?? "未知") · 卷可用 \(Format.bytes(to.volumeFree))"]
        if let reason = try store.pendingCalibration(root: to.root) {
            result.warnings.insert("pending_calibration")
            result.metadata["pendingReason"] = reason
            result.header.append("待校准，沿用上次有效快照 · \(reason)")
        }
        after.annotate(&result, path: path)
        if command == "ls" {
            result.metadata["snapshot"] = to.id
            result.metadata["at"] = at
            result.metadata["minSharePercent"] = nullable(minShare)
            if after.dirs[path] == nil || after.blocked(path) { result.warnings.insert("path_not_indexed") }
            let childDepth = path.split(separator: "/").count - to.root.split(separator: "/").count + 1
            for (type, entries) in [("dir", after.dirs), ("file", after.files)] where matches(type) {
                for entry in entries.values where entry.depth == childDepth && PathUtil.parent(entry.path) == path {
                    guard !after.blocked(entry.path) else { continue }
                    let share = total.flatMap { $0 > 0 ? Double(entry.bytes) * 100 / Double($0) : nil }
                    if let minShare, (share ?? 0) <= minShare { continue }
                    let pct = share.map { String(format: "%.2f%%", $0) } ?? "—"
                    result.rows.append(QueryRow(path: entry.path, type: type, score: entry.bytes,
                        fields: ["bytes": entry.bytes, "sharePercent": nullable(share)], text: "\(Format.bytes(entry.bytes))  \(pct)"))
                }
            }
            return try result.render(self)
        }

        result.metadata["to"] = to.id
        result.metadata["toAt"] = at
        result.metadata["depth"] = nullable(depth)
        guard let from else {
            result.warnings.insert("missing_baseline")
            throw SnapshotQueryError.missingBaseline("没有可比的起始快照", output: try result.render(self))
        }
        let before = try QuerySnapshot(from, store: store)
        before.annotate(&result, path: path, prefix: "from")
        let fromAt = result.dates.string(from: from.finishedAt)
        result.metadata["from"] = from.id
        result.metadata["fromAt"] = fromAt
        result.header.insert("基准 #\(from.id) \(fromAt)", at: 0)
        if before.coverage?.volumeUUID == nil || after.coverage?.volumeUUID == nil {
            result.warnings.insert("volume_identity_unknown")
        }

        // 任一跳过目录会影响它的上级汇总，但不妨碍比较兄弟项。
        var unreliable = Set<String>()
        for skipped in before.skipped.union(after.skipped) where PathUtil.isSameOrAncestor(path, of: skipped) {
            var ancestor = skipped
            while unreliable.insert(ancestor).inserted && ancestor != path { ancestor = PathUtil.parent(ancestor) }
        }
        let volumeDelta = to.volumeUsed - from.volumeUsed
        let initial = before.bytes(path, type: "dir")
        let net = unreliable.contains(path) ? nil : initial.flatMap { old in total.map { $0 - old } }
        result.metadata["volumeDeltaBytes"] = volumeDelta
        result.metadata["beforeBytes"] = nullable(initial)
        result.metadata["afterBytes"] = nullable(total)
        result.metadata["deltaBytes"] = nullable(net)
        result.metadata["comparableDeltaBytes"] = nullable(net)
        result.metadata["unattributedBytes"] = nullable(net.map { volumeDelta - $0 })
        if net == nil { result.warnings.insert("incomplete_scope") }
        result.header.append("整卷 \(Format.delta(volumeDelta)) · 目标 \(net.map(Format.delta) ?? "未知") · 未归因 \(net.map { Format.delta(volumeDelta - $0) } ?? "未知")")

        var unavailable: [QueryJSON] = []
        let baseDepth = path.split(separator: "/").count - to.root.split(separator: "/").count
        for (type, old, new) in [("dir", before.dirs, after.dirs), ("file", before.files, after.files)] where matches(type) {
            for key in Set(old.keys).union(new.keys) {
                guard let entry = new[key] ?? old[key] else { continue }
                let level = entry.depth - baseDepth
                guard level > 0, level <= (depth ?? Int.max), PathUtil.isAncestor(path, of: key) else { continue }
                let a = before.bytes(key, type: type), b = after.bytes(key, type: type)
                guard let a, let b, !unreliable.contains(key) else {
                    let blocked = unreliable.contains(key) || before.blocked(key) || after.blocked(key)
                    let reason = blocked ? "skipped_or_denied" : "not_indexed"
                    result.warnings.insert(reason)
                    unavailable.append(["path": key, "type": type, "reason": reason,
                                        "beforeBytes": nullable(a), "afterBytes": nullable(b), "deltaBytes": NSNull()])
                    continue
                }
                let delta = b - a
                guard delta != 0, values["--change"] != (delta > 0 ? "down" : "up") else { continue }
                let score = sort == "after" ? b : (sort == "delta" ? delta : abs(delta))
                result.rows.append(QueryRow(path: key, type: type, score: score,
                    fields: ["depth": level, "beforeBytes": a, "afterBytes": b, "deltaBytes": delta],
                    text: "\(Format.delta(delta))  \(Format.bytes(a)) → \(Format.bytes(b))  第\(level)层"))
            }
        }
        unavailable.sort { ($0["path"] as? String ?? "") < ($1["path"] as? String ?? "") }
        result.metadata["unavailableCount"] = unavailable.count
        result.metadata["unavailable"] = Array(unavailable.prefix(limit ?? unavailable.count))
        return try result.render(self)
    }
}
