import Foundation

/// 只读 git 调用统一走这里：--no-optional-locks 保证 git status 不回写 index，
/// 否则盘点本身就会改掉“最后活动时间”。
public struct GitRunner: Sendable {
    public var workTree: String?
    public var gitDir: String?

    public init(workTree: String) { self.workTree = workTree }
    public init(gitDir: String) { self.gitDir = gitDir }

    public func run(_ arguments: [String], timeout: TimeInterval = 60, stdin: Data? = nil) -> ProcessResult {
        var full = ["--no-optional-locks"]
        if let gitDir { full += ["--git-dir=" + gitDir] }
        if let workTree { full += ["-C", workTree] }
        return Shell.run("git", full + arguments, environment: ["GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0"], stdin: stdin, timeout: timeout)
    }

    public func output(_ arguments: [String], timeout: TimeInterval = 60) -> String? {
        let result = run(arguments, timeout: timeout)
        return result.succeeded ? result.trimmedOutput : nil
    }

    public func count(_ arguments: [String], timeout: TimeInterval = 60) -> Int? {
        output(arguments, timeout: timeout).flatMap { Int($0) }
    }
}

enum GitFiles {
    /// 解析工作区里 .git 文件的 gitdir 指向。
    static func gitdirPointer(of worktree: String) -> String? {
        let file = worktree + "/.git"
        guard let info = FileStat.lstat(file), !info.isDirectory,
              let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") where line.hasPrefix("gitdir:") {
            let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            return raw.hasPrefix("/") ? PathUtil.normalize(raw) : PathUtil.normalize(worktree + "/" + raw)
        }
        return nil
    }

    /// worktree 路径 → .git/worktrees/<name>。
    static func adminNames(commonDir: String) -> [String: String] {
        var result: [String: String] = [:]
        let base = commonDir + "/worktrees"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] {
            guard let text = try? String(contentsOfFile: base + "/" + name + "/gitdir", encoding: .utf8) else { continue }
            var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if path.hasSuffix("/.git") { path.removeLast(5) }
            result[PathUtil.normalize(path)] = name
        }
        return result
    }

    static func mtime(_ path: String) -> Int64 { FileStat.lstat(path)?.modified ?? 0 }
}
