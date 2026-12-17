import Foundation

public struct ProcessResult: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public var timedOut: Bool

    public var succeeded: Bool { status == 0 && !timedOut }
    public var output: String { String(decoding: stdout, as: UTF8.self) }
    public var errorOutput: String { String(decoding: stderr, as: UTF8.self) }
    public var trimmedOutput: String { output.trimmingCharacters(in: .whitespacesAndNewlines) }
}

public enum Shell {
    /// GUI App 从 Finder 启动时 PATH 很短，这里补上常见的安装位置。
    static let searchDirectories: [String] = {
        var directories = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for extra in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !directories.contains(extra) {
            directories.append(extra)
        }
        return directories
    }()

    static func agentSearchPath(_ program: String) -> String {
        let folder = PathUtil.parent(program)
        let extra = program.hasPrefix("/") && !folder.contains(":") && !searchDirectories.contains(folder) ? [folder] : []
        return (searchDirectories + extra).joined(separator: ":")
    }

    private static let resolvedCache = Locked<[String: String]>([:])

    public static func which(_ name: String) -> String? {
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        if let cached = resolvedCache.withValue({ $0[name] }), FileManager.default.isExecutableFile(atPath: cached) { return cached }
        for directory in searchDirectories {
            let candidate = directory + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) {
                resolvedCache.withValue { $0[name] = candidate }
                return candidate
            }
        }
        return nil
    }

    public static func run(
        _ executable: String,
        _ arguments: [String],
        cwd: String? = nil,
        environment: [String: String] = [:],
        stdin: Data? = nil,
        timeout: TimeInterval = 120
    ) -> ProcessResult {
        guard let path = which(executable) else {
            return ProcessResult(status: 127, stdout: Data(), stderr: Data("找不到可执行文件：\(executable)".utf8), timedOut: false)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var env = ProcessInfo.processInfo.environment
        // 继承来的这些变量会让 git 忽略 -C / --git-dir，把检查跑到别的仓库上。
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE", "GIT_PREFIX"] {
            env.removeValue(forKey: key)
        }
        env["PATH"] = searchDirectories.joined(separator: ":")
        env["LC_ALL"] = "C"
        for (key, value) in environment { env[key] = value }
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        let inPipe = stdin.map { _ in Pipe() }
        process.standardInput = inPipe ?? FileHandle.nullDevice
        if let inPipe {
            // 命令在读取输入前退出时，用写入错误代替进程级 SIGPIPE。
            _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }

        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()
        group.enter()
        DispatchQueue.global().async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        do {
            try process.run()
        } catch {
            return ProcessResult(status: 126, stdout: Data(), stderr: Data("启动失败：\(error.localizedDescription)".utf8), timedOut: false)
        }
        if let inPipe, let stdin {
            DispatchQueue.global().async {
                try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        }

        let timedOut = Locked(false)
        let killer = DispatchWorkItem {
            timedOut.withValue { $0 = true }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        process.waitUntilExit()
        killer.cancel()
        group.wait()
        return ProcessResult(status: process.terminationStatus, stdout: outData, stderr: errData, timedOut: timedOut.withValue { $0 })
    }
}

/// 简单的加锁容器。
public final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    public init(_ value: Value) { self.value = value }

    @discardableResult
    public func withValue<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
