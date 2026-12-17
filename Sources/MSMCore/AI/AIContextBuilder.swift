import Foundation

/// 把扫描缓存、快照、规则、git 盘点和清理记录汇总成发给模型的一份上下文。
public struct AIContextBuilder {
    let engine: Engine

    public init(engine: Engine) {
        self.engine = engine
    }

    public func build(path rawPath: String, inventory: GitInventory?) throws -> AIContext {
        let path = PathUtil.normalize(rawPath)
        guard let node = try engine.cache.node(path: path) else {
            throw MSMError("\(PathUtil.display(path)) 不在扫描缓存里，请先扫描")
        }
        guard let root = try engine.cache.root(containing: path) else {
            throw MSMError("\(PathUtil.display(path)) 不在扫描缓存里，请先扫描")
        }

        let latest = try engine.sessions.latest(root: root.path)
        let previous = try latest.flatMap { try engine.sessions.previous(of: $0) }
        let previousEntries = try previous.map { try engine.sessions.entries(of: $0.id) } ?? [:]
        let history = (try? engine.sessions.history(of: path, limit: 1_000_000)) ?? []

        var growthPoints = history.map { AIContext.GrowthPoint(at: AITime.string($0.session.finishedAt), bytes: $0.bytes) }
        if growthPoints.count > 12 { growthPoints = Array(growthPoints.suffix(12)) }
        let previousBytes = previousEntries[path]?.bytes
        let growth = AIContext.Growth(
            points: growthPoints,
            previousSnapshotAt: previous.map { AITime.string($0.finishedAt) },
            previousBytes: previousBytes,
            deltaSincePrevious: previousBytes.map { node.totalBytes - $0 },
            firstSeenAt: history.first.map { AITime.string($0.session.finishedAt) }
        )

        let children = makeChildren(of: node, path: path, targetBytes: node.totalBytes, previous: previousEntries, hasNextLayer: true)

        let rules = engine.rules.rulesCovering(path: path).map { rule in
            AIContext.Rule(
                id: rule.id, title: rule.title, ecosystem: rule.ecosystem, risk: rule.risk.title,
                summary: rule.summary, recovery: rule.recovery
            )
        }

        let cleanupHistory = ((try? engine.cleanups.history(for: path)) ?? [])
            .sorted { $0.date > $1.date }
            .prefix(5)
            .map { hit in
                AIContext.CleanupRecord(
                    date: AITime.string(hit.date), path: hit.path, removedBytes: hit.removedBytes,
                    source: hit.source, relation: hit.relation.rawValue
                )
            }

        return AIContext(
            path: path,
            isDirectory: node.totalDirs > 0 || FileStat.lstat(path)?.isDirectory == true,
            bytes: node.totalBytes,
            files: node.totalFiles,
            directories: node.totalDirs,
            modifiedAt: AITime.string(node.newest),
            createdAt: FileStat.birthTime(path).flatMap { AITime.string($0) },
            growth: growth,
            children: children,
            rules: rules,
            git: gitReferences(path: path, inventory: inventory),
            cleanupHistory: Array(cleanupHistory),
            protectedReason: ProtectedPaths(config: engine.config).protectingPath(for: path)
        )
    }

    /// 两层子项：每层先按大小降序取前 10，再只保留不小于目标大小 5% 的项。
    private func makeChildren(
        of node: CachedNode, path: String, targetBytes: Int64,
        previous: [String: SnapshotEntry], hasNextLayer: Bool
    ) -> [AIContext.Child] {
        struct Item {
            var path: String
            var name: String
            var bytes: Int64
            var modified: Int64
            var isDirectory: Bool
            var childNode: CachedNode?
        }

        var items: [Item] = []
        for child in (try? engine.cache.children(of: node.id)) ?? [] {
            items.append(Item(
                path: PathUtil.join(path, child.name), name: child.name, bytes: child.totalBytes,
                modified: child.newest, isDirectory: true, childNode: child
            ))
        }
        for file in (try? engine.cache.bigFiles(of: node.id)) ?? [] {
            items.append(Item(
                path: PathUtil.join(path, file.name), name: file.name, bytes: file.bytes,
                modified: file.modified, isDirectory: false, childNode: nil
            ))
        }

        let limit = Double(targetBytes) * 0.05
        let top = items.sorted { $0.bytes > $1.bytes }.prefix(10).filter { Double($0.bytes) >= limit }
        return top.map { item in
            let previousBytes = previous[item.path]?.bytes
            let nested = hasNextLayer && item.isDirectory
                ? item.childNode.map { makeChildren(of: $0, path: item.path, targetBytes: targetBytes, previous: previous, hasNextLayer: false) }
                : nil
            return AIContext.Child(
                path: item.path,
                isDirectory: item.isDirectory,
                bytes: item.bytes,
                share: targetBytes > 0 ? rounded(Double(item.bytes) / Double(targetBytes)) : 0,
                modifiedAt: AITime.string(item.modified),
                previousBytes: previousBytes,
                delta: previousBytes.map { item.bytes - $0 },
                children: nested
            )
        }
    }

    private func gitReferences(path: String, inventory: GitInventory?) -> [AIContext.GitRef] {
        guard let inventory else { return [] }
        var inside: (clone: GitClone, worktree: GitWorktree)?
        var contains: [(clone: GitClone, worktree: GitWorktree)] = []
        for clone in inventory.allClones {
            for worktree in clone.worktrees {
                if PathUtil.isSameOrAncestor(worktree.path, of: path) {
                    if inside == nil || worktree.path.count > inside!.worktree.path.count {
                        inside = (clone, worktree)
                    }
                } else if PathUtil.isAncestor(path, of: worktree.path) {
                    contains.append((clone, worktree))
                }
            }
        }
        contains.sort { $0.worktree.lastActivity > $1.worktree.lastActivity }

        func reference(_ pair: (clone: GitClone, worktree: GitWorktree), relation: String) -> AIContext.GitRef {
            AIContext.GitRef(
                path: pair.worktree.path,
                remoteURL: pair.clone.remoteURL,
                branch: pair.worktree.branch,
                state: pair.worktree.state.title,
                unpushedCommits: pair.clone.unpushedCommits,
                lastActivity: AITime.string(pair.worktree.lastActivity),
                relation: relation
            )
        }

        var result: [AIContext.GitRef] = []
        if let inside { result.append(reference(inside, relation: "inside")) }
        result.append(contentsOf: contains.prefix(5).map { reference($0, relation: "contains") })
        return result
    }

    private func rounded(_ value: Double) -> Double {
        (value * 10_000).rounded() / 10_000
    }
}
