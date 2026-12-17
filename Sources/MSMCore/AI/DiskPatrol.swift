import Foundation

public struct PatrolPreferences: Codable, Equatable, Sendable {
    public var intervalHours = 0
    public var dailyHour: Int?
    public var powerOnly: Bool?
    public var idleOnly: Bool?
    public var priority: String?
    public var autoAI = false
    public var minimumMB = 200
    public var watch = ""
    public var instructions = ""
    public init() {}

    public var watchedPaths: [String] {
        var seen = Set<String>()
        return watch.split(separator: "\n").map { PathUtil.normalize(String($0)) }.filter { seen.insert($0).inserted }
    }

    public var scheduleLabel: String {
        if let dailyHour { return String(format: "每天 %02d:00 静默扫描", dailyHour) }
        return intervalHours > 0 ? "每 \(intervalHours) 小时扫描" : "定时扫描未开启"
    }

    public func due(lastAttempt: Date?, lastScan: Date?, now: Date = Date()) -> Bool {
        let last = [lastAttempt, lastScan].compactMap { $0 }.max() ?? .distantPast
        if let dailyHour, (0...23).contains(dailyHour) {
            let calendar = Calendar.current
            guard let slot = calendar.date(bySettingHour: dailyHour, minute: 0, second: 0, of: now) else { return false }
            return now >= slot && last < slot
        }
        guard intervalHours > 0 else { return false }
        return now.timeIntervalSince(last) >= Double(intervalHours) * 3600
    }
}

/// 仅从已有快照与清理记录生成建议。路径只在本地展示，模型通过编号引用。
public struct DiskPatrol: Codable, Sendable {
    public struct Finding: Codable, Identifiable, Sendable {
        public var path: String
        public var reason: String
        public var bytes: Int64
        public var id: String { path }
    }

    public var session: ScanSession
    public var usedDelta: Int64?
    public var findings: [Finding]
    public var skipped: Int

    public init(engine: Engine, report: ScanReport, preferences: PatrolPreferences) throws {
        session = report.to
        usedDelta = report.volumeUsedDelta
        let after = try engine.sessions.entries(of: report.to.id)
        let before = try report.from.map { try engine.sessions.entries(of: $0.id) } ?? [:]
        let diff = SnapshotDiff(before: before, after: after, root: report.root,
                                threshold: Int64(max(1, min(1_000_000, preferences.minimumMB))) * 1_000_000)
        skipped = diff.topSkipped.count
        var items: [Finding] = []
        func add(_ path: String, _ reason: String, _ bytes: Int64) {
            guard items.count < 10, bytes > 0, path != report.root,
                  let node = diff.node(path), node.after != nil, !node.isSkipped, !node.isUnderSkipped,
                  !items.contains(where: { $0.path == path }) else { return }
            items.append(Finding(path: path, reason: reason, bytes: bytes))
        }
        for path in preferences.watchedPaths.prefix(4) {
            if let entry = after[path] { add(path, "关注目录", entry.bytes) }
        }
        for item in report.regrowth.sorted(by: { $0.regrownBytes > $1.regrownBytes }).prefix(2) {
            add(item.path, "清理后回涨", item.regrownBytes)
        }
        if report.from != nil {
            for node in diff.sources(filter: .grew).sorted(by: { ($0.real ?? 0) > ($1.real ?? 0) }).prefix(5) {
                if node.before != nil { add(node.path, "较上次增长", node.real ?? 0) }
            }
        }
        // 对大容器继续下钻，避免 /Users 与家目录挤掉真正占空间的目录。
        var large = diff.children(of: report.root)
        for _ in 0..<3 {
            large = large.flatMap { node -> [SnapshotDiffNode] in
                let children = diff.children(of: node.path).filter { ($0.after ?? 0) > 0 }
                if (node.after ?? 0) > report.to.totalBytes / 3,
                   children.reduce(Int64(0), { $0 + ($1.after ?? 0) }) > (node.after ?? 0) / 2 {
                    return children
                }
                return [node]
            }
        }
        for node in large.sorted(by: { ($0.after ?? 0) > ($1.after ?? 0) }) {
            add(node.path, "占用较大", node.after ?? 0)
        }
        findings = items
    }

    public func prompt(instructions: String) -> String {
        let lines = findings.enumerated().map { i, item in
            let name = PathUtil.lastComponent(item.path)
            let known = ["DerivedData", ".gradle", "Caches", "node_modules", ".git", "Applications", "Downloads", "Library"]
            return "#\(i + 1) \(known.contains(name) ? name : "目录") \(item.reason) \(Format.bytes(item.bytes))"
        }
        return """
        你是磁盘分析助手。只给两三条简短中文建议，用 #编号 指出优先检查项、理由和应保留内容。
        不调用工具，不执行操作，不输出命令。未知目录用途不要猜测。增长量不代表可释放量，各项不能相加。
        卷可用 \(Format.bytes(session.volumeFree))，卷总量 \(Format.bytes(session.volumeTotal))，跳过 \(skipped) 处。
        \(lines.joined(separator: "\n"))
        用户偏好：\(instructions.prefix(1000))
        """
    }
}
