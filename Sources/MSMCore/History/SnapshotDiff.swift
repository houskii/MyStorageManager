import Foundation

/// 一次快照对比里的筛选条件。
public enum SnapshotDiffFilter: String, CaseIterable, Sendable {
    case all, grew, shrank, added, removed, skipped
}

public enum SnapshotDiffStatus: String, Sendable {
    case added, removed, grew, shrank, skipped, unchanged
}

public struct SnapshotDiffNode: Identifiable, Hashable, Sendable {
    public var id: String { path }
    public var path: String
    public var name: String
    public var depth: Int
    public var before: Int64?
    public var after: Int64?
    /// 两侧大小的差，没有扣掉未授权跳过。
    public var delta: Int64
    /// 扣掉未授权跳过后的真实变化；跳过路径自身为 nil。
    public var real: Int64?
    /// 其下未授权跳过目录在“有数的一侧”的大小合计，用于「另有 X 未授权跳过」。
    public var hidden: Int64
    /// 这一行本身就是没扫到的目录。
    public var isSkipped: Bool
    /// 在某个未授权跳过目录下面，界面不展开。
    public var isUnderSkipped: Bool
    public var status: SnapshotDiffStatus
}

/// 未授权跳过目录的扣减口径。快照对比和磁盘页共用，避免一边扣一边不扣。
public struct SkippedAdjustment: Sendable {
    public let paths: [String]
    private let skippedSet: Set<String>
    private let beforeSizes: [String: Int64]
    private let afterSizes: [String: Int64]
    private let adjustmentByAncestor: [String: Int64]
    private let hiddenByAncestor: [String: Int64]
    private let beforeByAncestor: [String: Int64]

    public init(skipped: Set<String>, before: [String: Int64], after: [String: Int64]) {
        let usable = skipped.filter { !Self.isSystemVolumes($0) }
        var top: [String] = []
        var topSet = Set<String>()
        for path in usable.sorted(by: { $0.utf8.count < $1.utf8.count }) {
            var covered = topSet.contains(path)
            if !covered {
                var p = PathUtil.parent(path)
                while !p.isEmpty {
                    if topSet.contains(p) { covered = true; break }
                    if p == "/" { break }
                    p = PathUtil.parent(p)
                }
            }
            if covered { continue }
            top.append(path)
            topSet.insert(path)
        }
        paths = top
        skippedSet = topSet
        beforeSizes = before
        afterSizes = after

        var adj: [String: Int64] = [:]
        var hid: [String: Int64] = [:]
        var bef: [String: Int64] = [:]
        for item in top {
            let b = before[item] ?? 0
            let a = after[item] ?? 0
            let d = a - b
            let k: Int64 = if let av = after[item], av > 0 { av } else if let bv = before[item] { bv } else { a }
            adj[item, default: 0] += d
            var p = PathUtil.parent(item)
            while !p.isEmpty {
                adj[p, default: 0] += d
                hid[p, default: 0] += k
                bef[p, default: 0] += b
                if p == "/" { break }
                p = PathUtil.parent(p)
            }
        }
        adjustmentByAncestor = adj
        hiddenByAncestor = hid
        beforeByAncestor = bef
    }

    public func isSkipped(_ path: String) -> Bool { skippedSet.contains(path) }

    public func isUnderSkipped(_ path: String) -> Bool {
        guard !skippedSet.isEmpty, path != "/" else { return false }
        var p = PathUtil.parent(path)
        while !p.isEmpty {
            if skippedSet.contains(p) { return true }
            if p == "/" { break }
            p = PathUtil.parent(p)
        }
        return false
    }

    /// 跳过目录在“有数的一侧”的大小：重扫后还没读到时用上一次的大小，授权重扫后用这一次的大小。
    public func knownBytes(of path: String) -> Int64 {
        if let after = afterSizes[path], after > 0 { return after }
        if let before = beforeSizes[path] { return before }
        return afterSizes[path] ?? 0
    }

    public func delta(of path: String) -> Int64 {
        (afterSizes[path] ?? 0) - (beforeSizes[path] ?? 0)
    }

    /// 某个路径下（含自身）所有顶层跳过目录带来的假变化。
    public func adjustment(for path: String) -> Int64 {
        adjustmentByAncestor[path] ?? 0
    }

    public func hidden(under path: String) -> Int64 {
        hiddenByAncestor[path] ?? 0
    }

    /// 百分比的分母：上一次大小扣掉其中未授权跳过的部分。
    public func percentBase(path: String, before: Int64?) -> Int64? {
        guard let before else { return nil }
        return before - (beforeByAncestor[path] ?? 0)
    }

    public var skippedBytes: Int64 {
        paths.reduce(0) { $0 + knownBytes(of: $1) }
    }

    private static func isSystemVolumes(_ path: String) -> Bool {
        path == "/System/Volumes" || PathUtil.isAncestor("/System/Volumes", of: path)
    }
}

public struct SnapshotDiffSummary: Sendable {
    public var grewBytes: Int64 = 0
    public var grewCount = 0
    public var shrankBytes: Int64 = 0
    public var shrankCount = 0
    public var skippedBytes: Int64 = 0
    public var skippedCount = 0
}

/// 两份快照的差异。所有“真实变化”都在这里扣掉未授权跳过的目录：
/// `real(path) = delta(path) − Σ delta(其下顶层跳过目录)`。
public struct SnapshotDiff: Sendable {
    public let root: String
    public let threshold: Int64
    public let nodes: [String: SnapshotDiffNode]
    public let topSkipped: [SnapshotDiffNode]
    public let adjustment: SkippedAdjustment
    private let childrenByParent: [String: [SnapshotDiffNode]]
    /// 全部变化来源和汇总在构造时（后台）算好，界面刷新时直接读，不再递归遍历。
    private var allSources: [SnapshotDiffNode] = []
    private var cachedSummary = SnapshotDiffSummary()

    public init(
        before: [String: SnapshotEntry],
        after: [String: SnapshotEntry],
        root: String,
        threshold: Int64
    ) {
        self.root = root
        self.threshold = threshold

        var skippedPaths = Set<String>()
        for (path, entry) in before where entry.skipped {
            skippedPaths.insert(path)
        }
        for (path, entry) in after where entry.skipped {
            skippedPaths.insert(path)
        }
        // 大小要取两侧的完整数据：上一次跳过、这次授权后重扫到的目录，delta 应该按这次的大小算。
        let adjustment = SkippedAdjustment(
            skipped: skippedPaths,
            before: before.mapValues(\.bytes),
            after: after.mapValues(\.bytes)
        )
        self.adjustment = adjustment

        var allPaths = Set(before.keys).union(after.keys)
        allPaths.insert(root)
        allPaths = allPaths.filter { $0 == root || PathUtil.isAncestor(root, of: $0) }

        var nodes: [String: SnapshotDiffNode] = [:]
        for path in allPaths {
            let beforeBytes = before[path]?.bytes
            let afterBytes = after[path]?.bytes
            let delta = (afterBytes ?? 0) - (beforeBytes ?? 0)
            let isSkipped = adjustment.isSkipped(path)
            let isUnderSkipped = adjustment.isUnderSkipped(path)
            let real: Int64? = isSkipped ? nil : delta - adjustment.adjustment(for: path)
            let status: SnapshotDiffStatus
            if isSkipped {
                status = .skipped
            } else if beforeBytes == nil {
                status = .added
            } else if afterBytes == nil {
                status = .removed
            } else if let real, real > 0 {
                status = .grew
            } else if let real, real < 0 {
                status = .shrank
            } else {
                status = .unchanged
            }
            let depth = path == root ? 0 : (PathUtil.components(of: path, under: root)?.count ?? 0)
            nodes[path] = SnapshotDiffNode(
                path: path, name: PathUtil.lastComponent(path), depth: depth,
                before: beforeBytes, after: afterBytes, delta: delta, real: real,
                hidden: adjustment.hidden(under: path), isSkipped: isSkipped,
                isUnderSkipped: isUnderSkipped, status: status
            )
        }
        self.nodes = nodes
        topSkipped = adjustment.paths.compactMap { nodes[$0] }.sorted { $0.path < $1.path }
        var children: [String: [SnapshotDiffNode]] = [:]
        for item in nodes.values where item.path != root {
            guard !item.isUnderSkipped else { continue }
            var parent = PathUtil.parent(item.path)
            while parent != root, nodes[parent] == nil {
                let next = PathUtil.parent(parent)
                if next == parent { break }
                parent = next
            }
            guard parent == root || nodes[parent] != nil else { continue }
            children[parent, default: []].append(item)
        }
        childrenByParent = children
        allSources = computeSources(filter: .all)
        cachedSummary = computeSummary(allSources)
    }

    public func node(_ path: String) -> SnapshotDiffNode? { nodes[path] }

    /// 快照里存在的最近祖先前缀相同的子项。
    public func children(of path: String) -> [SnapshotDiffNode] {
        childrenByParent[path] ?? []
    }

    public func passes(_ node: SnapshotDiffNode, filter: SnapshotDiffFilter = .all) -> Bool {
        if node.isSkipped { return filter == .all || filter == .skipped }
        guard !node.isUnderSkipped, let real = node.real, abs(real) >= threshold else { return false }
        switch filter {
        case .all: return true
        case .grew: return real > 0
        case .shrank: return real < 0
        case .added: return node.before == nil
        case .removed: return node.after == nil
        case .skipped: return false
        }
    }

    /// 最深的变化来源：自己满足条件，且没有同方向、同样满足条件的子项。
    /// 这样父子都变大时只算最深的那个，合计不会重复。
    public func sources(filter: SnapshotDiffFilter = .all) -> [SnapshotDiffNode] {
        filter == .all ? allSources : computeSources(filter: filter)
    }

    private func computeSources(filter: SnapshotDiffFilter) -> [SnapshotDiffNode] {
        if filter == .skipped { return topSkipped }
        var result: [SnapshotDiffNode] = []
        func walk(_ node: SnapshotDiffNode) {
            let children = children(of: node.path)
            let childSources = children
                // 只比较正负号：两个字节数直接相乘会溢出（几百 GB × 几百 GB 超过 Int64），Swift 会直接崩溃。
                .filter { passes($0, filter: filter) && !$0.isSkipped && ($0.real ?? 0).signum() * (node.real ?? 0).signum() >= 0 }
            if node.path != root, passes(node, filter: filter), !node.isSkipped, childSources.isEmpty {
                result.append(node)
            }
            for child in children { walk(child) }
        }
        if let rootNode = nodes[root] { walk(rootNode) }
        if filter == .all { result.append(contentsOf: topSkipped) }
        return result
    }

    public func summary() -> SnapshotDiffSummary { cachedSummary }

    private func computeSummary(_ sources: [SnapshotDiffNode]) -> SnapshotDiffSummary {
        var result = SnapshotDiffSummary()
        for node in sources where !node.isSkipped {
            guard let real = node.real else { continue }
            if real > 0 {
                result.grewBytes += real
                result.grewCount += 1
            } else if real < 0 {
                result.shrankBytes += real
                result.shrankCount += 1
            }
        }
        result.skippedBytes = adjustment.skippedBytes
        result.skippedCount = topSkipped.count
        return result
    }

    public func percent(for node: SnapshotDiffNode) -> String? {
        guard let real = node.real else { return nil }
        return Format.changePercent(real, from: adjustment.percentBase(path: node.path, before: node.before))
    }
}
