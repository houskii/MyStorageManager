import Foundation

public enum SnapshotQueryError: LocalizedError, CustomStringConvertible {
    case invalid(String)
    case unavailable(String)
    /// 无基准时仍可向 CLI 输出终点的已知信息。
    case missingBaseline(String, output: String)

    public var exitCode: Int32 {
        if case .invalid = self { return 2 }
        return 3
    }

    public var description: String {
        switch self {
        case .invalid(let message), .unavailable(let message), .missingBaseline(let message, _): return message
        }
    }
    public var errorDescription: String? { description }
}

public enum SnapshotCLI {
    /// 不启动事务，允许调用者在同一 SQLite 读事务中固定多个查询的视图。
    public static func run(_ args: [String], engine: Engine) throws -> String {
        let query = try QueryOptions(args)
        switch query.command {
        case "ls", "diff": return try query.snapshots(engine)
        default: return try query.cleanups(engine.cleanups)
        }
    }
}

enum QueryPoint {
    case id(Int64)
    case time(Date)

    init(_ value: String) throws {
        if let id = Int64(value), id > 0 {
            self = .id(id)
            return
        }
        let format = ISO8601DateFormatter()
        format.formatOptions.insert(.withFractionalSeconds)
        guard value.range(of: #"(Z|[+-]\d\d:?\d\d)$"#, options: .regularExpression) != nil,
              let date = format.date(from: value) ?? ISO8601DateFormatter().date(from: value) else {
            throw SnapshotQueryError.invalid("需要快照 ID 或带时区的 ISO 8601 时间：\(value)")
        }
        self = .time(date)
    }
}

struct QueryOptions {
    let command: String
    var target: String?
    var values = [String: String]()
    var flags = Set<String>()
    var start: QueryPoint?
    var end: QueryPoint?
    var sort: String = ""
    var limit: Int?
    var depth: Int?
    var minShare: Double?

    init(_ args: [String]) throws {
        command = args.first ?? ""
        let sorts: [String]
        let options: Set<String>
        switch command {
        case "ls":
            sorts = ["size", "share", "name"]
            options = ["--at", "--top", "--min-share", "--type"]
        case "diff":
            sorts = ["abs", "delta", "after", "name"]
            options = ["--from", "--to", "--top", "--depth", "--type", "--change"]
        case "history":
            sorts = ["removed", "name"]
            options = ["--runs", "--top", "--type"]
        case "habits":
            sorts = ["count", "removed", "recent"]
            options = []
        default: throw SnapshotQueryError.invalid("未知快照查询：\(command)")
        }
        var tokens = args.dropFirst().makeIterator()
        var literal = false
        while let arg = tokens.next() {
            if !literal && arg == "--" { literal = true; continue }
            if literal || !arg.hasPrefix("-") {
                guard command != "habits", target == nil, !arg.isEmpty else {
                    throw SnapshotQueryError.invalid("无效的位置参数：\(arg)")
                }
                target = arg
                continue
            }
            if arg == "--json" || arg == "--asc" || (arg == "--all" && command != "habits") {
                guard flags.insert(arg).inserted else { throw SnapshotQueryError.invalid("重复参数：\(arg)") }
                continue
            }
            let pair = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            guard options.contains(key) || key == "--sort", values[key] == nil else {
                throw SnapshotQueryError.invalid("未知或重复参数：\(arg)")
            }
            guard let value = pair.count == 2 ? String(pair[1]) : tokens.next(), !value.isEmpty, !value.hasPrefix("--") else {
                throw SnapshotQueryError.invalid("\(key) 缺少值")
            }
            values[key] = value
        }
        let all = flags.contains("--all")
        if all, let conflict = ["--top", "--depth", "--min-share"].first(where: { values[$0] != nil }) {
            throw SnapshotQueryError.invalid("--all 与 \(conflict) 冲突")
        }
        for (key, choices) in [("--sort", sorts), ("--type", ["dir", "file"]), ("--change", ["up", "down"]), ("--runs", ["all"])] {
            if let value = values[key], !choices.contains(value) {
                throw SnapshotQueryError.invalid("\(key) 可选 \(choices.joined(separator: ", "))")
            }
        }
        for key in ["--top", "--depth"] {
            if let value = values[key], (Int(value) ?? 0) <= 0 { throw SnapshotQueryError.invalid("\(key) 必须是正整数") }
        }
        if let value = values["--min-share"] {
            guard let pct = Double(value), (0...100).contains(pct) else { throw SnapshotQueryError.invalid("--min-share 必须在 0 到 100 之间") }
        }
        if command == "history", let target {
            guard (Int64(target) ?? 0) > 0, values["--runs"] == nil else {
                throw SnapshotQueryError.invalid("清理 ID 必须是正整数，不能与 --runs 同用")
            }
        }
        sort = values["--sort"] ?? sorts[0]
        limit = all || command == "habits" ? nil : (values["--top"].flatMap(Int.init) ?? (command == "history" ? 50 : 10))
        depth = all ? nil : (values["--depth"].flatMap(Int.init) ?? 2)
        minShare = all ? nil : (values["--min-share"].flatMap(Double.init) ?? 1)
        start = try values["--from"].map(QueryPoint.init)
        end = try (values["--at"] ?? values["--to"]).map(QueryPoint.init)
    }

    func matches(_ type: String) -> Bool { values["--type"] == nil || values["--type"] == type }
}

typealias QueryJSON = [String: Any]
func nullable<T>(_ value: T?) -> Any { value.map { $0 as Any } ?? NSNull() }

struct QueryRow {
    let path: String
    let type: String
    let score: Int64?
    var secondary: Int64 = 0
    let fields: QueryJSON
    let text: String
}

struct QueryResult {
    var metadata: QueryJSON = [:]
    var header: [String] = []
    var warnings = Set<String>()
    var rows: [QueryRow] = []
    let dates = ISO8601DateFormatter()

    mutating func render(_ query: QueryOptions) throws -> String {
        let ascending = query.flags.contains("--asc")
        rows.sort { a, b in
            if query.sort == "name" {
                let lhs = PathUtil.lastComponent(a.path), rhs = PathUtil.lastComponent(b.path)
                if lhs != rhs { return ascending ? lhs < rhs : lhs > rhs }
            } else if a.score != b.score {
                guard let left = a.score else { return false }
                guard let right = b.score else { return true }
                return ascending ? left < right : left > right
            }
            if a.secondary != b.secondary { return a.secondary > b.secondary }
            return a.path < b.path
        }
        let visible = rows.prefix(query.limit ?? rows.count)
        let coverage = warnings.isEmpty ? "complete" : "partial"
        if query.flags.contains("--json") {
            metadata["schema"] = 1
            metadata["command"] = query.command
            metadata["coverage"] = coverage
            metadata["warnings"] = warnings.sorted()
            metadata["matched"] = rows.count
            metadata["returned"] = visible.count
            metadata["limit"] = nullable(query.limit)
            metadata["sort"] = query.sort
            metadata["asc"] = ascending
            metadata["type"] = query.values["--type"]
            metadata["change"] = query.values["--change"]
            metadata["items"] = visible.map { row in
                var fields = row.fields
                fields["path"] = row.path
                fields["type"] = row.type
                return fields
            }
            let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        }
        header.append("返回 \(visible.count) / 匹配 \(rows.count) · \(coverage) " + warnings.sorted().joined(separator: ", "))
        return (header + visible.map { "\($0.text)  \($0.type)  \($0.path)" }).joined(separator: "\n")
    }
}
