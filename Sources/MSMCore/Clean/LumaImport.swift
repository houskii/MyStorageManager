import Foundation

/// 导入 LumaSweeper 的本地清理记录，让“这里之前清理过吗”从第一天就有历史可查。
public enum LumaImport {
    public static let defaultPath = PathUtil.home + "/Library/Application Support/LumaSweeper/clean-records.json"

    private struct Record: Decodable {
        struct Detail: Decodable {
            var path: String
            var sizeBytes: Int64?
            var status: String?
            var action: [String: EmptyObject]?
        }
        struct EmptyObject: Decodable {}

        var id: String
        var createdAt: Double
        var name: String?
        var command: String?
        var path: String?
        var sizeBytes: Int64?
        var status: String?
        var errorMessage: String?
        var action: [String: EmptyObject]?
        var pathDetails: [Detail]?
    }

    public struct Summary: Sendable {
        public var imported: Int
        public var skipped: Int
    }

    public static func run(engine: Engine, path: String = defaultPath) throws -> Summary {
        guard let data = FileManager.default.contents(atPath: path) else { throw MSMError("找不到 LumaSweeper 记录：\(path)") }
        let records = try JSONDecoder().decode([Record].self, from: data)
        let store = engine.cleanups
        var summary = Summary(imported: 0, skipped: 0)
        for record in records {
            let externalID = "luma:" + record.id
            if try store.db.scalarInt("SELECT id FROM cleanup_run WHERE external_id = ?", [externalID]) != nil {
                summary.skipped += 1
                continue
            }
            let date = Date(timeIntervalSinceReferenceDate: record.createdAt)
            let mode: DeletionMode = record.action?.keys.contains("deleteImmediately") == true ? .delete : .trash
            let details = record.pathDetails ?? [Record.Detail(path: record.path ?? "", sizeBytes: record.sizeBytes, status: record.status, action: record.action)]
            let estimated = details.reduce(0) { $0 + ($1.sizeBytes ?? 0) }
            let runID = try store.beginRun(
                title: record.name ?? record.command ?? "LumaSweeper 清理", source: "LumaSweeper", mode: mode,
                volumeFree: 0, estimated: estimated, sessionBefore: nil, startedAt: date, externalID: externalID
            )
            var removed: Int64 = 0
            var counts = (succeeded: 0, failed: 0, skipped: 0)
            for (seq, detail) in details.enumerated() where !detail.path.isEmpty {
                let status: ItemStatus = detail.status == "succeeded" ? .succeeded : (detail.status == "skipped" ? .skipped : .failed)
                switch status {
                case .succeeded: counts.succeeded += 1
                case .failed: counts.failed += 1
                case .skipped: counts.skipped += 1
                }
                let size = detail.sizeBytes ?? 0
                if status == .succeeded { removed += size }
                try store.addItem(CleanupItemRecord(
                    run: runID, seq: seq, path: PathUtil.normalize(detail.path), ruleID: nil, kind: "path",
                    action: detail.action?.keys.contains("deleteImmediately") == true ? "delete" : mode.rawValue,
                    bytesBefore: size, bytesAfter: status == .succeeded ? 0 : size, status: status, message: nil, detail: nil
                ))
            }
            try store.finishRun(
                id: runID, finishedAt: date, volumeFree: 0, measuredBefore: estimated, measuredAfter: estimated - removed,
                succeeded: counts.succeeded, failed: counts.failed, skipped: counts.skipped, sessionAfter: nil
            )
            summary.imported += 1
        }
        return summary
    }
}
