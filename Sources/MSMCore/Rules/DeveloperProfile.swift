import Foundation

/// 每个建议只对应一个明确目录。通配符、整套命令及用户自己的规则不能通过类型批量启用。
public enum DeveloperProfile: String, CaseIterable, Codable, Sendable, Identifiable {
    case client, python, node, ai, other
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .client: "客户端"
        case .python: "Python"
        case .node: "Node.js"
        case .ai: "AI 工具"
        case .other: "其他"
        }
    }

    public var rules: [CleanupRule] {
        let ids: [String]
        switch self {
        case .client:
            ids = ["gradle.caches-versions", "xcode.derived-data-stale", "gradle.build-cache",
                   "harmony.hvigor-project-caches", "cocoapods.cache", "kotlin.konan-prebuilt",
                   "android.build-tools", "xcode.coresimulator-caches"]
        case .python:
            ids = ["python.pip-cache", "python.uv-macos-cache", "python.uv-cache"]
        case .node:
            ids = ["node.npm-cache", "node.npx-stale", "node.yarn-cache", "node.bun-cache"]
        case .ai:
            ids = BuiltinRules.ai.map(\.id)
        case .other:
            ids = ["homebrew.downloads", "system.diagnostic-reports", "go.build-cache", "rust.cargo-registry-cache"]
        }
        return ids.compactMap { id in BuiltinRules.all.first { $0.id == id } }
    }
}

extension CleanupRule {
    public var profilePath: String? {
        let paths: [String]
        switch target {
        case .paths(let roots): paths = roots
        case .aged(let target): paths = target.parents
        case .versioned(let target): paths = target.parents
        case .command: return nil
        }
        guard paths.count == 1, let path = paths.first, !path.contains("*"), !path.contains("?") else { return nil }
        return path
    }

    var isAICache: Bool { BuiltinRules.ai.contains { $0.id == id } && !isCustom }
}

extension AppConfig {
    public var enabledRuleCount: Int {
        (BuiltinRules.all + customRules).filter { ruleOverrides[$0.id]?.enabled ?? $0.enabled }.count
    }

    /// 缓存缺失时不触发扫描。再核对目录身份，防止把已消失、替换或指向别处的目录加入规则。
    public func detectedBytes(for rule: CleanupRule, cache: TreeCache) -> Int64? {
        detectedBytes(for: rule, cache: cache, home: PathUtil.home)
    }

    func detectedBytes(for rule: CleanupRule, cache: TreeCache, home: String) -> Int64? {
        guard let raw = rule.profilePath, raw.hasPrefix("~/") else { return nil }
        let path = PathUtil.join(home, String(raw.dropFirst(2)))
        guard let node = try? cache.node(path: path), node.nodeFlags.isEmpty,
              let info = FileStat.lstat(path), info.isDirectory,
              node.ino == Int64(bitPattern: info.inode),
              FileStat.realPath(path).map(PathUtil.normalize) == path,
              ProtectedPaths(config: self).protectingPath(for: path) == nil else { return nil }
        return node.totalBytes
    }

    /// 只写入本次手动变更的开关。取消类型筛选不会重置旧规则，也不会丢失保留策略。
    @discardableResult
    public mutating func applyProfiles(_ profiles: Set<DeveloperProfile>, changes: [String: Bool],
                                       cache: TreeCache) -> [String] {
        applyProfiles(profiles, changes: changes, cache: cache, home: PathUtil.home)
    }

    @discardableResult
    mutating func applyProfiles(_ profiles: Set<DeveloperProfile>, changes: [String: Bool],
                                cache: TreeCache, home: String) -> [String] {
        developerProfiles = DeveloperProfile.allCases.filter(profiles.contains)
        let suggestions = developerProfiles.flatMap(\.rules)
        var unavailable: [String] = []
        for (id, enabled) in changes {
            if enabled {
                guard let rule = suggestions.first(where: { $0.id == id }),
                      detectedBytes(for: rule, cache: cache, home: home) != nil else {
                    unavailable.append(id)
                    continue
                }
            } else if !BuiltinRules.all.contains(where: { $0.id == id }) {
                continue
            }
            ruleOverrides[id, default: RuleOverride()].enabled = enabled
        }
        return unavailable.sorted()
    }
}
