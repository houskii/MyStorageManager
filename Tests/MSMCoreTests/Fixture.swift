import Foundation
@testable import MSMCore

/// 临时目录夹具：每个测试独立的数据目录和文件树，结束时删除。
final class Fixture {
    let root: String
    let dataDir: String

    init() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("msm-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // 用 realpath（不用 resolvingSymlinksInPath，它会去掉 /private），与 git 输出的路径保持一致。
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(base.path, &buffer) != nil else { throw MSMError("realpath 失败") }
        root = PathUtil.normalize(String(cString: buffer))
        dataDir = root + "/.msm-data"
        Self.isolateGit(in: root)
    }

    deinit {
        try? FileManager.default.removeItem(atPath: root)
    }

    func engine() throws -> Engine {
        try Engine(paths: AppPaths(root: dataDir))
    }

    func path(_ relative: String) -> String { root + "/" + relative }

    @discardableResult
    func write(_ relative: String, bytes: Int, content: String? = nil) throws -> String {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: PathUtil.parent(full), withIntermediateDirectories: true)
        let data = content.map { Data($0.utf8) } ?? Data(repeating: 0x5A, count: bytes)
        FileManager.default.createFile(atPath: full, contents: data)
        return full
    }

    func append(_ relative: String, bytes: Int) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path(relative)))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(repeating: 0x41, count: bytes))
        try handle.close()
    }

    @discardableResult
    func git(_ arguments: [String], in directory: String) throws -> String {
        let result = Shell.run("git", ["-c", "core.hooksPath=/dev/null"] + arguments, cwd: directory, timeout: 120)
        guard result.succeeded else { throw MSMError("git \(arguments.joined(separator: " ")) 失败：\(result.errorOutput)") }
        return result.trimmedOutput
    }

    /// 让测试里的所有 git 调用（包括被测代码）不读用户的全局配置：不触发公司钩子，结果可复现。
    private static let isolation: Void = {
        let config = NSTemporaryDirectory() + "msm-tests-gitconfig"
        let text = "[user]\n\tname = msm-test\n\temail = msm-test@example.com\n[init]\n\tdefaultBranch = main\n[advice]\n\tdetachedHead = false\n"
        FileManager.default.createFile(atPath: config, contents: Data(text.utf8))
        setenv("GIT_CONFIG_GLOBAL", config, 1)
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
    }()

    private static func isolateGit(in _: String) { _ = isolation }
}
