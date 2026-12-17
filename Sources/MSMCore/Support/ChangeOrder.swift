import Foundation

/// 「较上次快照增量」列的分组顺序：增加的、减少的、无变化（`nil` 和 0 都算无变化）。
/// 只比较分组和幅度，两个无变化之间返回 `.orderedSame`，由调用方再按大小兜底。
public enum ChangeOrder {
    private enum Group {
        case increase, decrease, unchanged
    }

    public static func compare(_ lhs: Int64?, _ rhs: Int64?, increasesFirst: Bool) -> ComparisonResult {
        let left = group(lhs)
        let right = group(rhs)
        if left != right {
            // 两个方向里无变化都排最后。
            if left == .unchanged { return .orderedDescending }
            if right == .unchanged { return .orderedAscending }
            // 增加的在前：lhs 增加时排前面；减少的在前则反过来。
            if left == .increase { return increasesFirst ? .orderedAscending : .orderedDescending }
            return increasesFirst ? .orderedDescending : .orderedAscending
        }
        switch left {
        case .unchanged:
            return .orderedSame
        case .increase:
            // 增量大的在前。
            return magnitudeOrder(lhs, rhs, descending: true)
        case .decrease:
            // 减得多的在前，也就是数值更小的在前。
            return magnitudeOrder(lhs, rhs, descending: false)
        }
    }

    private static func group(_ value: Int64?) -> Group {
        guard let value, value != 0 else { return .unchanged }
        return value > 0 ? .increase : .decrease
    }

    private static func magnitudeOrder(_ lhs: Int64?, _ rhs: Int64?, descending: Bool) -> ComparisonResult {
        guard let lhs, let rhs else { return .orderedSame }
        if lhs == rhs { return .orderedSame }
        if descending { return lhs > rhs ? .orderedAscending : .orderedDescending }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }
}
