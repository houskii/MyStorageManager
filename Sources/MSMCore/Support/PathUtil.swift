import Foundation

public enum PathUtil {
    // 强制转为原生 Swift UTF-8 String，避免 NSPathStore2 桥接引发慢速 Unicode 比较。
    public static let home: String = String(decoding: NSHomeDirectory().utf8, as: UTF8.self)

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
        return String(decoding: path.utf8, as: UTF8.self)
    }

    /// 用于展示：把 home 前缀替换成 ~。
    public static func display(_ path: String) -> String {
        if path == home { return "~" }
        if isAncestor(home, of: path) { return "~" + String(path.utf8.dropFirst(home.utf8.count))! }
        return path
    }

    public static func isAncestor(_ ancestor: String, of path: String) -> Bool {
        let a = ancestor.utf8
        let p = path.utf8
        if a.count == 1 && a.first == 47 { // "/"
            return p.count > 1 && p.first == 47
        }
        guard p.count > a.count else { return false }
        let boundary = p.index(p.startIndex, offsetBy: a.count)
        guard p[boundary] == 47 else { return false }
        return p.starts(with: a)
    }

    public static func isSameOrAncestor(_ ancestor: String, of path: String) -> Bool {
        ancestor == path || isAncestor(ancestor, of: path)
    }

    /// 返回 path 相对 root 的组件（不含 root 本身）。path 不在 root 下时返回 nil。
    public static func components(of path: String, under root: String) -> [String]? {
        if path == root { return [] }
        guard isAncestor(root, of: path) else { return nil }
        let skip = root == "/" ? 1 : root.utf8.count + 1
        let start = path.utf8.index(path.utf8.startIndex, offsetBy: skip)
        return path[start...].split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    }

    public static func join(_ base: String, _ name: String) -> String {
        base == "/" ? "/" + name : base + "/" + name
    }

    /// 纯原生 UTF-8 切片，避免 (path as NSString) 产生 NSPathStore2 桥接对象污染字典和 SwiftUI 比较。
    public static func parent(_ path: String) -> String {
        let utf8 = path.utf8
        guard !utf8.isEmpty else { return "" }
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 47 { break }
            end = prev
        }
        if end == utf8.startIndex { return "/" }
        var cursor = end
        while cursor > utf8.startIndex {
            let prev = utf8.index(before: cursor)
            if utf8[prev] == 47 {
                if prev == utf8.startIndex { return "/" }
                return String(decoding: utf8[utf8.startIndex..<prev], as: UTF8.self)
            }
            cursor = prev
        }
        return ""
    }

    public static func lastComponent(_ path: String) -> String {
        let utf8 = path.utf8
        guard !utf8.isEmpty else { return "" }
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 47 { break }
            end = prev
        }
        if end == utf8.startIndex { return "/" }
        var cursor = end
        while cursor > utf8.startIndex {
            let prev = utf8.index(before: cursor)
            if utf8[prev] == 47 {
                return String(decoding: utf8[cursor..<end], as: UTF8.self)
            }
            cursor = prev
        }
        return String(decoding: utf8[utf8.startIndex..<end], as: UTF8.self)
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
