import Foundation

public enum PathUtil {
    public static let home: String = NSHomeDirectory()

    /// 展开 ~，去掉末尾斜杠，把 /System/Volumes/Data 前缀折叠成用户可见路径。
    public static func normalize(_ raw: String) -> String {
        var path = raw
        if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + path.dropFirst(1) }
        if !path.hasPrefix("/") { path = FileManager.default.currentDirectoryPath + "/" + path }
        // 不用 standardizingPath：它会按磁盘状态悄悄去掉 /private 前缀，结果不稳定。
        var parts: [Substring] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: true) {
            if component == "." { continue }
            if component == ".." { _ = parts.popLast(); continue }
            parts.append(component)
        }
        path = "/" + parts.joined(separator: "/")
        let dataPrefix = "/System/Volumes/Data"
        if path.hasPrefix(dataPrefix + "/") { path = String(path.dropFirst(dataPrefix.count)) }
        return path
    }

    /// 用于展示：把 home 前缀替换成 ~。
    public static func display(_ path: String) -> String {
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    public static func isAncestor(_ ancestor: String, of path: String) -> Bool {
        if ancestor == "/" { return path.hasPrefix("/") && path != "/" }
        return path.count > ancestor.count && path.hasPrefix(ancestor) && path[path.index(path.startIndex, offsetBy: ancestor.count)] == "/"
    }

    public static func isSameOrAncestor(_ ancestor: String, of path: String) -> Bool {
        ancestor == path || isAncestor(ancestor, of: path)
    }

    /// 返回 path 相对 root 的组件（不含 root 本身）。path 不在 root 下时返回 nil。
    public static func components(of path: String, under root: String) -> [String]? {
        if path == root { return [] }
        guard isAncestor(root, of: path) else { return nil }
        let rest = root == "/" ? path.dropFirst(1) : path.dropFirst(root.count + 1)
        return rest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    public static func join(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }

    public static func parent(_ path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    public static func lastComponent(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// 最简单的 glob：只在单个路径组件中支持 * 和 ?。
    public static func expandGlob(_ pattern: String) -> [String] {
        let normalized = normalize(pattern)
        guard normalized.contains("*") || normalized.contains("?") else {
            return FileManager.default.fileExists(atPath: normalized) ? [normalized] : []
        }
        var results = ["/"]
        for component in normalized.split(separator: "/").map(String.init) {
            var next: [String] = []
            for base in results {
                if component.contains("*") || component.contains("?") {
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
                    for name in names.sorted() where fnmatch(component, name, 0) == 0 {
                        next.append(join(base, name))
                    }
                } else {
                    let candidate = join(base, component)
                    if FileManager.default.fileExists(atPath: candidate) { next.append(candidate) }
                }
            }
            results = next
            if results.isEmpty { break }
        }
        return results
    }
}
