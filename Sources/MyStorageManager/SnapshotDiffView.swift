import MSMCore
import SwiftUI

/// 批量展开只遍历内存里的快照。只有单独点开的路径才会请求缓存明细。
struct DiskExpansion: Equatable {
    enum Mode { case manual, matches, all }
    let mode: Mode
    init(mode: Mode = .manual) { self.mode = mode }

    var opened = Set<String>()
    var revealed = Set<String>()
    var zeros = Set<String>()
    private(set) var stopped = Set<String>()

    mutating func toggle(_ line: DiskLine) {
        let path = line.id
        if line.open {
            opened = opened.filter { !PathUtil.isSameOrAncestor(path, of: $0) }
            zeros = zeros.filter { !PathUtil.isSameOrAncestor(path, of: $0) }
            revealed = revealed.filter { !PathUtil.isSameOrAncestor(path, of: $0) }
        } else {
            opened.insert(path)
        }
        // 批量展开后再手动开关，自动展开到此为止，子目录需逐层打开。
        if mode != .manual { stopped.insert(path) }
    }

    mutating func reveal(_ path: String, under root: String) {
        var parent = path
        while PathUtil.isAncestor(root, of: parent) {
            opened.insert(parent)
            parent = PathUtil.parent(parent)
            revealed.insert(parent)
            zeros.insert(parent)
        }
    }
}

/// 普通浏览、仅看变化和文字搜索分别记忆层级。调节筛选项只改变可见行。
@Observable
final class SnapshotDiffState {
    var fromID: Int64?
    var toID: Int64?
    var comparing = false
    var changesOnly = false
    var normal = DiskExpansion()
    var changes = DiskExpansion(mode: .matches)
    var search = DiskExpansion(mode: .matches)
    var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var expansion: DiskExpansion {
        get { searching ? search : (changesOnly ? changes : normal) }
        set {
            if searching { search = newValue }
            else if changesOnly { changes = newValue }
            else { normal = newValue }
        }
    }
    var root: String?
    var query = ""
    var showInspector = true
}

struct DiskPeriod: Equatable {
    var from: ScanSession?
    var to: ScanSession?
    var historical: Bool
    var title: String

    var net: Int64? {
        guard let from, let to, from.root == to.root, from.finishedAt < to.finishedAt,
              from.volumeTotal > 0, to.volumeTotal > 0 else { return nil }
        return to.volumeUsed - from.volumeUsed
    }

    static func addedShare(_ delta: Int64?, totalAdded: Int64) -> Double? {
        guard let delta, delta > 0, totalAdded > 0 else { return nil }
        return Double(delta) / Double(totalAdded)
    }

    static func addedShareText(_ ratio: Double?) -> String {
        guard let ratio, ratio > 0 else { return "—" }
        let value = ratio * 100
        if value > 100 { return ">100%" }
        if value < 0.1 { return "<0.1%" }
        return String(format: "%.1f%%", value)
    }

    static func addedShareHelp(delta: Int64?, totalAdded: Int64, hasPeriod: Bool) -> String {
        guard hasPeriod else { return "缺少可比快照" }
        guard let delta, delta != 0 else { return "未变化" }
        guard delta > 0 else { return "该项为减少，不计入新增占比" }
        guard totalAdded > 0 else { return "本次对比没有新增项" }
        let pct = Double(delta) / Double(totalAdded) * 100
        let raw = pct < 0.1 ? "<0.1%" : String(format: "%.1f%%", pct)
        let note = pct > 100 ? "（\(raw)，超过 100% 截断显示）" : "（\(raw)）"
        return "\(signed(delta)) ÷ 本次总新增 \(signed(totalAdded))\(note)。仅统计增长项，父子目录不能相加。"
    }

    static func percent(_ ratio: Double?) -> String {
        guard let ratio else { return "—" }
        let value = abs(ratio) * 100
        return (ratio < 0 ? "−" : "") + (value > 0 && value < 0.1 ? "<0.1%" : String(format: "%.1f%%", value))
    }

    static func signed(_ delta: Int64) -> String {
        delta < 0 ? "−" + Format.bytes(-delta) : Format.delta(delta)
    }
}

/// Snapshot rows form an index for filtering collapsed branches. Only opened directories
/// need the cache's smaller entries and large files. Historical comparisons stay read-only.
struct DiskTree: Equatable {
    // SwiftUI 比较树时只看版本，避免递归比较快照字典。
    private(set) var revision = UUID()
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision == rhs.revision }
    let root: String
    var total: Int64
    var children: [String: [DiskRow]] = [:]
    var loaded = Set<String>()
    var composition: [DiskRow] = []
    var warning: String?
    private var indexed: [String: DiskRow] = [:]

    init(root: String, total: Int64) {
        self.root = root
        self.total = total
    }

    /// 根目录直接子项中所有增长项的增量之和，作为「新增占比」的分母（父子不重复计入）。
    var rootAddedBytes: Int64 {
        (children[root] ?? []).reduce(Int64(0)) { sum, row in
            guard let d = row.delta, d > 0 else { return sum }
            let (next, overflow) = sum.addingReportingOverflow(d)
            return overflow ? Int64.max : next
        }
    }

    static func read(root: String, period: DiskPeriod, store: SessionStore, cache: TreeCache,
                     opening: Set<String>, initial: Bool) throws -> DiskTree {
        let before = try period.from.map { try store.entries(of: $0.id) } ?? [:]
        let after = try period.to.map { try store.entries(of: $0.id) } ?? [:]
        let priorFiles = try period.from.map { try store.fileEntries(of: $0.id) } ?? [:]
        let files = try period.to.map { try store.fileEntries(of: $0.id) } ?? [:]
        let old = try period.from.flatMap { try store.coverage(of: $0.id) }
        let current = try period.to.flatMap { try store.coverage(of: $0.id) }
        if let a = old?.volumeUUID, let b = current?.volumeUUID, a != b {
            throw MSMError("所选快照来自不同磁盘，无法比较")
        }
        let fileParents = Set(files.keys.map(PathUtil.parent))
        let diff = SnapshotDiff(before: before, after: after, root: root, threshold: 0)
        var tree = DiskTree(root: root, total: after[root]?.bytes ?? 0)
        if let reason = try store.pendingCalibration(root: root) {
            tree.warning = "待校准 · " + reason
        } else if period.from != nil && old == nil || period.to != nil && current == nil {
            tree.warning = "旧快照未采集文件历史"
        } else if !diff.adjustment.paths.isEmpty {
            tree.warning = "部分目录未采集"
        } else if period.to != nil, current?.fullIndexPaths.contains(where: { PathUtil.isSameOrAncestor($0, of: root) }) != true {
            tree.warning = "仅比较已收录项"
        }
        func complete(_ coverage: SnapshotCoverage?, _ path: String) -> Bool {
            coverage?.fullIndexPaths.contains(where: { PathUtil.isSameOrAncestor($0, of: path) }) == true &&
                !diff.adjustment.paths.contains(where: { PathUtil.isSameOrAncestor($0, of: path) })
        }
        for node in diff.nodes.values where node.path != root && !node.isUnderSkipped {
            guard let entry = after[node.path] else { continue }
            // Old snapshots only cover directories above a size threshold. A missing
            // entry is not evidence of a new or deleted path.
            let previous = node.before ?? (complete(old, node.path) ? 0 : nil)
            let known = previous != nil && !node.isSkipped
            let row = DiskRow(path: node.path, name: node.name, bytes: entry.bytes, files: entry.files,
                              dirs: 0, newest: 0, isDirectory: true, flags: [],
                              previousBytes: known ? previous : nil, delta: known ? node.real : nil,
                              expandable: fileParents.contains(node.path) || !diff.children(of: node.path).isEmpty,
                              isSkipped: node.isSkipped, hiddenSkipped: node.hidden,
                              percentBase: diff.adjustment.percentBase(path: node.path, before: previous))
            tree.indexed[node.path] = row
            tree.children[PathUtil.parent(node.path), default: []].append(row)
        }
        for (p, entry) in files {
            let previous = priorFiles[p]?.bytes ?? (complete(old, p) ? 0 : nil)
            let row = DiskRow(path: p, name: PathUtil.lastComponent(p), bytes: entry.bytes, files: 1,
                              dirs: 0, newest: 0, isDirectory: false, flags: [],
                              previousBytes: previous, delta: previous.map { entry.bytes - $0 }, percentBase: previous)
            tree.indexed[p] = row
            tree.children[PathUtil.parent(p), default: []].append(row)
        }
        // A missing path is a removal only when the destination explicitly indexed it.
        if current?.fullIndexPaths.isEmpty == false {
            for (entries, directory) in [(before, true), (priorFiles, false)] {
                for (path, entry) in entries where path != root && tree.indexed[path] == nil && complete(current, path) {
                    let row = DiskRow(path: path, name: PathUtil.lastComponent(path), bytes: 0, files: 0,
                                      dirs: 0, newest: 0, isDirectory: directory, flags: [],
                                      previousBytes: entry.bytes, delta: -entry.bytes, expandable: directory,
                                      removed: true, percentBase: entry.bytes)
                    tree.children[PathUtil.parent(path), default: []].append(row)
                }
            }
        }
        if !period.historical {
            if let node = try cache.node(path: root) { tree.total = node.totalBytes }
            try tree.populate([root], cache: cache)
            try tree.populate(opening, cache: cache)
            if initial && opening.isEmpty {
                var path = root
                for _ in 0..<3 {
                    guard let largest = tree.children[path]?.filter({ $0.expandable }).max(by: { $0.bytes < $1.bytes }),
                          largest.bytes > tree.total / 6 else { break }
                    path = largest.path
                    try tree.populate([path], cache: cache)
                }
            }
        }
        // Split dominant directories for the capacity bar, never add parent and child.
        var parts = tree.children[root] ?? []
        for _ in 0..<3 {
            guard let largest = parts.max(by: { $0.bytes < $1.bytes }), largest.bytes > tree.total / 3,
                  let next = tree.children[largest.path], !next.isEmpty else { break }
            parts.removeAll { $0.path == largest.path }
            parts += next
        }
        tree.composition = Array(parts.sorted { $0.bytes > $1.bytes }.prefix(5))
        return tree
    }

    mutating func populate(_ paths: Set<String>, cache: TreeCache) throws {
        let updates = try Self.fetchChildren(paths: paths.subtracting(loaded), root: root, indexed: indexed, cache: cache)
        applyPopulated(updates)
    }

    /// 仅从缓存读取待展开目录的直接子项，避免跨线程整份拷贝 DiskTree 的大字典。
    static func fetchChildren(
        paths: Set<String>,
        root: String,
        indexed: [String: DiskRow],
        cache: TreeCache
    ) throws -> [String: [DiskRow]] {
        var updates: [String: [DiskRow]] = [:]
        for path in paths {
            guard PathUtil.isSameOrAncestor(root, of: path) else { continue }
            guard let id = try cache.nodeID(for: path) else {
                updates[path] = []
                continue
            }
            var rows = try cache.children(of: id, limit: -1).map { child in
                let p = PathUtil.join(path, child.name)
                var row = indexed[p] ?? DiskRow(path: p, name: child.name, bytes: child.totalBytes,
                    files: child.totalFiles, dirs: child.totalDirs, newest: child.newest,
                    isDirectory: true, flags: child.nodeFlags, isSkipped: child.nodeFlags.contains(.skipped))
                row.dirs = child.totalDirs
                row.newest = child.newest
                row.flags = child.nodeFlags
                row.expandable = !child.nodeFlags.contains(.skipped) && (child.totalDirs > 0 || child.ownFiles > 0)
                return row
            }
            rows += try cache.bigFiles(of: id).map { file in
                let p = PathUtil.join(path, file.name)
                return indexed[p] ?? DiskRow(path: p, name: file.name, bytes: file.bytes,
                        files: 1, dirs: 0, newest: file.modified, isDirectory: false, flags: [])
            }
            updates[path] = rows
        }
        return updates
    }

    mutating func applyPopulated(_ updates: [String: [DiskRow]]) {
        guard !updates.isEmpty else { return }
        revision = UUID()
        for (path, fetched) in updates {
            loaded.insert(path)
            if fetched.isEmpty { continue }
            let present = Set(fetched.map(\.path))
            var merged = fetched
            merged += (children[path] ?? []).filter { $0.removed && !present.contains($0.path) }
            children[path] = merged
        }
    }

    func indexedSubset(for paths: Set<String>) -> [String: DiskRow] {
        var sub: [String: DiskRow] = [:]
        for parent in paths {
            for row in children[parent] ?? [] {
                if let entry = indexed[row.path] { sub[row.path] = entry }
            }
        }
        return sub
    }
}

struct DiskRemainder: Identifiable, Equatable {
    let parent: String
    let depth: Int
    let count: Int
    let zero: Bool
    var id: String { (zero ? "zero:" : "more:") + parent }
}

struct DiskListing {
    var rows: [DiskLine] = []
    var rowByID: [String: DiskRow] = [:]
    var rootRemainders: [DiskRemainder] = []
}

struct DiskLine: Identifiable, Equatable {
    let row: DiskRow
    var id: String { row.path }
    let trail: [Bool]
    let last: Bool
    let open: Bool
    let branch: Bool
    // 放在最后一项的整棵子树之后，不把「其余项目」伪装成可选、可清理的文件。
    var remainders: [DiskRemainder] = []
}

extension DiskTree {
    func lines(expansion: DiskExpansion, only: Bool, query: String, filter: DiskFilter,
               sort: DiskSortComparator, verdicts: [String: DiskConclusionKind]) -> DiskListing {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searchPath = search.contains("/")
        let filtering = !search.isEmpty || only || filter.isActive
        var matches = Set<String>()
        var ancestors = Set<String>()
        if filtering {
            for (parent, rows) in children {
                if Task.isCancelled { return DiskListing() }
                let base = parent == root ? total : indexed[parent]?.bytes ?? rows.reduce(0) { $0 + $1.bytes }
                for row in rows {
                    guard !only || row.deltaSortKey != 0, filter.size.matches(row.bytes),
                          filter.delta.matches(row), filter.share.matches(row.bytes, of: base),
                          filter.conclusion.matches(verdicts[row.path] ?? .none),
                          search.isEmpty || (searchPath ? row.path : row.name).localizedCaseInsensitiveContains(search) else { continue }
                    matches.insert(row.path)
                    var p = parent
                    while p != root && p != "/" && ancestors.insert(p).inserted { p = PathUtil.parent(p) }
                }
            }
        }
        var result = DiskListing()
        func walk(_ path: String, base: Int64, trail: [Bool], automatic: Bool) {
            guard !Task.isCancelled, let siblings = children[path] else { return }
            var up = 0.0, down = 0.0
            if only {
                for row in siblings {
                    let d = Double(row.deltaSortKey)
                    if d > 0 { up += d } else { down += d }
                }
            }
            var visible = [DiskRow]()
            for var row in siblings {
                if filtering && !matches.contains(row.path) && !ancestors.contains(row.path) { continue }
                let delta = Double(row.deltaSortKey)
                let denominator = only ? (delta > 0 ? up : down) : Double(base)
                row.ratio = denominator == 0 ? 0 : (only ? delta : Double(row.bytes)) / denominator
                row.kind = verdicts[row.path] ?? .none
                row.hasVerdict = row.kind != .none
                row.verdictScore = row.bytes
                visible.append(row)
            }
            visible.sort {
                let order = sort.compare($0, $1)
                return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
            }
            let all = automatic && expansion.mode == .all
            let showMore = all || expansion.revealed.contains(path)
            let showZero = all || expansion.zeros.contains(path)
            var hidden = 0, zeros = 0, rank = 0
            let displayed = visible.filter { row in
                if row.bytes == 0 {
                    if !showZero { zeros += 1 }
                    return showZero
                }
                rank += 1
                if showMore || (rank <= 20 && base > 0 && row.bytes > base / 100) { return true }
                hidden += 1
                return false
            }
            for (i, row) in displayed.enumerated() {
                let last = i == displayed.count - 1 && hidden == 0 && zeros == 0
                let known = children[row.path]?.isEmpty == false
                let branch = filtering ? ancestors.contains(row.path) :
                    (known || (!loaded.contains(row.path) && !row.removed && row.expandable))
                let inherited = automatic && !expansion.stopped.contains(row.path)
                let open = branch && (expansion.opened.contains(row.path) || (inherited && known))
                result.rows.append(DiskLine(row: row, trail: trail, last: last, open: open, branch: branch))
                result.rowByID[row.path] = row
                if open { walk(row.path, base: row.bytes, trail: trail + [!last], automatic: inherited) }
            }
            // 本层可能一项也没显示。子目录的提示挂在父行下，根目录单独显示。
            for (zero, count) in [(false, hidden), (true, zeros)] where count > 0 {
                let more = DiskRemainder(parent: path, depth: trail.count, count: count, zero: zero)
                if result.rows.isEmpty { result.rootRemainders.append(more) }
                else { result.rows[result.rows.count - 1].remainders.append(more) }
            }
        }
        walk(root, base: total, trail: [], automatic: expansion.mode != .manual)
        return result
    }
}

enum DiskSelectionLogic {
    struct Modifiers: Equatable {
        var toggle: Bool = false
        var shift: Bool = false
    }

    struct Outcome: Equatable {
        var selection: Set<String>
        var anchor: String?
    }

    static func apply(
        clicked: String,
        in orderedIDs: [String],
        current: Set<String>,
        anchor: String?,
        modifiers: Modifiers
    ) -> Outcome {
        if modifiers.shift {
            let effectiveAnchor = anchor.flatMap { orderedIDs.contains($0) ? $0 : nil }
                ?? orderedIDs.first { current.contains($0) }
                ?? clicked
            if let from = orderedIDs.firstIndex(of: effectiveAnchor),
               let to = orderedIDs.firstIndex(of: clicked) {
                let range = Set(orderedIDs[min(from, to)...max(from, to)])
                let next = modifiers.toggle ? current.union(range) : range
                return Outcome(selection: next, anchor: effectiveAnchor)
            }
            var next = modifiers.toggle ? current : Set<String>()
            next.insert(clicked)
            return Outcome(selection: next, anchor: clicked)
        }
        if modifiers.toggle {
            var next = current
            if !next.insert(clicked).inserted {
                next.remove(clicked)
            }
            return Outcome(selection: next, anchor: clicked)
        }
        return Outcome(selection: [clicked], anchor: clicked)
    }
}
