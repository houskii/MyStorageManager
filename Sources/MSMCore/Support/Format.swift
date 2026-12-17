import Foundation

public enum Format {
    /// 与 Finder 一致，按 1000 进制显示。
    public static func bytes(_ value: Int64) -> String {
        let magnitude = Double(abs(value))
        let sign = value < 0 ? "-" : ""
        let units = ["B", "KB", "MB", "GB", "TB"]
        var size = magnitude
        var unit = 0
        while size >= 1000, unit < units.count - 1 {
            size /= 1000
            unit += 1
        }
        if unit == 0 { return "\(sign)\(Int(size)) B" }
        let digits = size >= 100 ? 0 : 1
        return sign + String(format: "%.\(digits)f %@", size, units[unit])
    }

    /// 带符号的变化量，例如 "+1.2 GB"。
    public static func delta(_ value: Int64) -> String {
        value > 0 ? "+" + bytes(value) : bytes(value)
    }

    public static func percent(_ part: Int64, of whole: Int64) -> String {
        guard whole > 0 else { return "-" }
        let ratio = Double(part) / Double(whole) * 100
        if ratio > 0, ratio < 0.1 { return "<0.1%" }
        return String(format: "%.1f%%", ratio)
    }

    /// 相对上一次的变化幅度，写在绝对值后面：+0.6%、−12%、+340%。上一次没有或为 0 的新增项记 +100%；没有变化时返回 nil。
    public static func changePercent(_ delta: Int64, from previous: Int64?) -> String? {
        guard delta != 0 else { return nil }
        guard let previous, previous > 0 else { return delta > 0 ? "+100%" : nil }
        let magnitude = abs(Double(delta) / Double(previous) * 100)
        let sign = delta > 0 ? "+" : "−"
        // 太小时不带正负号，方向看颜色。
        if magnitude < 0.1 { return "<0.1%" }
        if magnitude < 10 { return sign + String(format: "%.1f%%", magnitude) }
        return sign + String(format: "%.0f%%", magnitude)
    }

    public static func relative(_ date: Date, now: Date = Date()) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 0 { return "刚刚" }
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86_400 { return "\(Int(seconds / 3600)) 小时前" }
        let days = Int(seconds / 86_400)
        if days < 60 { return "\(days) 天前" }
        if days < 730 { return "\(days / 30) 个月前" }
        return "\(days / 365) 年前"
    }

    public static func relative(epoch: Int64, now: Date = Date()) -> String {
        epoch > 0 ? relative(Date(timeIntervalSince1970: TimeInterval(epoch)), now: now) : "-"
    }

    private static let dateTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    public static func dateTime(_ date: Date) -> String { dateTimeFormatter.string(from: date) }

    public static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
        if seconds < 60 { return String(format: "%.1f 秒", seconds) }
        return "\(Int(seconds) / 60) 分 \(Int(seconds) % 60) 秒"
    }
}
