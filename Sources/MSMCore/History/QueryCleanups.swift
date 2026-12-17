import Foundation

private struct Habit {
    var runs: [Int64] = []
    var removed: Int64 = 0
    let lastAt: Date
}

private extension CleanupItemRecord {
    var recordedType: String {
        if let type { return type }
        if kind == "path-group" || kind.hasPrefix("git.") || kind == "dir" { return "dir" }
        return kind == "file" ? "file" : "unknown"
    }
}

extension QueryOptions {
    func cleanups(_ store: CleanupStore) throws -> String {
        var result = QueryResult()
        var runs = try store.runs(limit: -1).filter { !$0.isRunning }.sorted {
            ($0.finishedAt!, $0.id) > ($1.finishedAt!, $1.id)
        }
        if let target {
            guard let run = runs.first(where: { $0.id == Int64(target) }) else {
                throw SnapshotQueryError.unavailable("没有已结束的清理 #\(target)")
            }
            runs = [run]
        } else if command == "history", values["--runs"] == nil {
            runs = Array(runs.prefix(1))
        }
        result.metadata["runs"] = runs.map(\.id)
        result.metadata["at"] = nullable(runs.first?.finishedAt.map(result.dates.string))
        result.header.append("已结束的清理 · \(runs.count) 批")
        var habits = [String: Habit]()
        var unmeasured = 0
        var runDetails = [QueryJSON]()
        for run in runs {
            guard let date = run.finishedAt else { continue }
            let at = result.dates.string(from: date)
            let gain = run.volumeFreeBefore == 0 && run.volumeFreeAfter == 0 ? nil : run.volumeGain
            if command == "history" {
                runDetails.append(["run": run.id, "at": at, "source": run.source, "volumeGainBytes": nullable(gain)])
                result.header.append("#\(run.id) \(at) \(run.source) · 卷可用变化 \(gain.map(Format.delta) ?? "未知")")
            }
            var candidates = [String: CleanupItemRecord]()
            for item in try store.items(run: run.id) where item.kind != "command" {
                let type = item.recordedType
                let measured = run.source == "msm" && item.status != .skipped
                if !measured {
                    unmeasured += 1
                    if run.source != "msm" { result.warnings.insert("missing_measurement") }
                }
                if type == "unknown" { result.warnings.insert("unknown_type") }
                if command == "history" {
                    guard matches(type) else { continue }
                    let removed = measured ? item.removedBytes : nil
                    let fields: QueryJSON = [
                        "run": run.id, "seq": item.seq, "at": at, "action": item.action, "kind": item.kind,
                        "source": run.source, "ruleID": nullable(item.ruleID), "status": item.status.rawValue,
                        "message": nullable(item.message), "measured": measured,
                        "beforeBytes": nullable(item.status == .skipped ? nil : item.bytesBefore),
                        "afterBytes": nullable(measured ? item.bytesAfter : nil), "removedBytes": nullable(removed)
                    ]
                    let sizes = measured ? "\(Format.bytes(item.bytesBefore)) → \(Format.bytes(item.bytesAfter))" : "缺少实测"
                    let line = "#\(run.id) \(item.status.title) \(item.action) \(item.ruleID ?? "—")  \(sizes)  移除 \(removed.map(Format.bytes) ?? "—")"
                    result.rows.append(QueryRow(path: item.path, type: type, score: removed, fields: fields, text: line))
                } else if measured, item.status == .succeeded, item.removedBytes > 0, type != "unknown" {
                    let key = PathUtil.normalize(item.path)
                    if item.removedBytes > (candidates[key]?.removedBytes ?? 0) { candidates[key] = item }
                }
            }
            // 同批次中只保留最上层的成功汇总。多个同级文件仍各计字节，目录次数只加一。
            for (path, item) in candidates {
                var parent = PathUtil.parent(path)
                var covered = false
                while parent != path {
                    if candidates[parent]?.recordedType == "dir" { covered = true; break }
                    if parent == "/" { break }
                    parent = PathUtil.parent(parent)
                }
                if covered { continue }
                let dir = item.recordedType == "file" ? PathUtil.parent(path) : path
                if habits[dir]?.runs.last != run.id { habits[dir, default: Habit(lastAt: date)].runs.append(run.id) }
                habits[dir]?.removed += item.removedBytes
            }
        }
        result.metadata["unmeasuredCount"] = unmeasured
        if command == "history" { result.metadata["runDetails"] = runDetails }
        for (dir, habit) in habits {
            let last = result.dates.string(from: habit.lastAt)
            let score: Int64
            switch sort {
            case "recent": score = Int64(habit.lastAt.timeIntervalSince1970 * 1_000_000)
            case "removed": score = habit.removed
            default: score = Int64(habit.runs.count)
            }
            result.rows.append(QueryRow(path: dir, type: "dir", score: score, secondary: sort == "count" ? habit.removed : 0,
                fields: ["count": habit.runs.count, "removedBytes": habit.removed, "lastAt": last, "runs": habit.runs],
                text: "\(habit.runs.count) 次  \(Format.bytes(habit.removed))  最近 \(last)"))
        }
        return try result.render(self)
    }
}
