import Darwin
import Foundation

/// 常驻 dsh 的 Agent Client Protocol 客户端。
///
/// stdin/stdout 上每行一个 JSON-RPC 2.0 消息。一个客户端对应一个 dsh 进程：
/// 启动后握手一次，之后每次 `ask` 都在同一进程里新建会话，互不共享上下文。
public final class ACPClient: @unchecked Sendable {
    private struct ACPError: Error {
        var message: String
        var retryable: Bool

        init(_ message: String, retryable: Bool) {
            self.message = message
            self.retryable = retryable
        }
    }

    private final class ResponseBox {
        let condition = NSCondition()
        var result: [String: Any]?
        var error: ACPError?
        var finished = false
        /// 进程在这次请求等待期间退出时，是否属于可以重试的启动/写入阶段。
        var retryableOnExit = false

        func complete(result: [String: Any]?, error: ACPError?) {
            condition.lock()
            self.result = result
            self.error = error
            finished = true
            condition.broadcast()
            condition.unlock()
        }

        func wait(until deadline: Date) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            while !finished {
                if !condition.wait(until: deadline) { return finished }
            }
            return true
        }
    }

    private let command: String
    private let arguments: [String]
    private let workDirectory: String
    private let logPath: String

    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private let startLock = NSLock()

    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stdinPipe: Pipe?
    private var stdinHandle: FileHandle?
    private var logHandle: FileHandle?
    private var readThread: Thread?
    private var initialized = false
    private var nextID = 1
    private var generation = 0
    private var pending: [Int: ResponseBox] = [:]
    private var sessionText: [String: String] = [:]

    public init(command: String, arguments: [String], workDirectory: String, logPath: String) {
        self.command = command
        self.arguments = arguments
        self.workDirectory = workDirectory
        self.logPath = logPath
    }

    // MARK: - 对外接口

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return process?.isRunning == true
    }

    public var pid: Int32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let process, process.isRunning else { return nil }
        return process.processIdentifier
    }

    /// 后台启动并握手，让第一次分析不用等启动时间。
    public func warmUp() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            do {
                try self.ensureStarted()
            } catch {
                self.appendLog("warmUp 失败：\(error)")
            }
        }
    }

    public func ask(_ prompt: String, model: String, timeout: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    continuation.resume(returning: try performAsk(prompt, model: model, timeout: timeout))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func shutdown() {
        stateLock.lock()
        let process = self.process
        let stdin = stdinHandle
        stateLock.unlock()

        try? stdin?.close()
        if let process {
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning { process.terminate() }
        }
        stopProcess(failMessage: "dsh 进程已关闭")
    }

    // MARK: - 会话

    private func performAsk(_ prompt: String, model: String, timeout: TimeInterval) throws -> String {
        var retried = false
        while true {
            do {
                return try performAskOnce(prompt, model: model, timeout: timeout)
            } catch let error as ACPError where error.retryable && !retried {
                // 只在启动或写入失败时重试一次；已经发出去的 prompt 不重试。
                retried = true
                appendLog("启动/写入失败，重试一次：\(error.message)")
                stopProcess(failMessage: "dsh 进程已退出")
                continue
            } catch let error as ACPError {
                throw MSMError(error.message)
            }
        }
    }

    private func performAskOnce(_ prompt: String, model: String, timeout: TimeInterval) throws -> String {
        try ensureStarted()

        let newSession = try request(
            "session/new",
            params: ["cwd": workDirectory, "mcpServers": []],
            timeout: timeout
        )
        guard let sessionID = newSession["sessionId"] as? String else {
            throw ACPError("dsh 没有返回 sessionId", retryable: false)
        }

        // 切模型失败不影响分析，profile 的默认模型仍然可用。
        if !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                _ = try request(
                    "session/set_config_option",
                    params: ["sessionId": sessionID, "configId": "model", "value": model],
                    timeout: timeout
                )
            } catch {
                appendLog("设置模型失败（继续使用默认模型）：\(error)")
            }
        }

        stateLock.lock()
        sessionText[sessionID] = ""
        stateLock.unlock()

        do {
            let response = try request(
                "session/prompt",
                params: ["sessionId": sessionID, "prompt": [["type": "text", "text": prompt]]],
                timeout: timeout,
                cancelSession: sessionID
            )
            let text = takeSessionText(sessionID)
            let stopReason = response["stopReason"] as? String
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, stopReason != "end_turn" {
                throw ACPError("dsh 没有返回内容（stopReason：\(stopReason ?? "无")）", retryable: false)
            }
            _ = try? request("session/close", params: ["sessionId": sessionID], timeout: min(5, timeout))
            return text
        } catch {
            _ = try? request("session/close", params: ["sessionId": sessionID], timeout: min(5, timeout))
            stateLock.lock()
            sessionText.removeValue(forKey: sessionID)
            stateLock.unlock()
            throw error
        }
    }

    private func takeSessionText(_ sessionID: String) -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sessionText.removeValue(forKey: sessionID) ?? ""
    }

    // MARK: - 进程生命周期

    private func ensureStarted() throws {
        startLock.lock()
        defer { startLock.unlock() }

        stateLock.lock()
        let ready = initialized && process?.isRunning == true
        stateLock.unlock()
        if ready { return }

        stopProcess(failMessage: "dsh 进程已退出")
        try startProcess()
        do {
            _ = try request(
                "initialize",
                params: [
                    "protocolVersion": 1,
                    "clientCapabilities": [
                        "fs": ["readTextFile": false, "writeTextFile": false],
                        "terminal": false,
                    ],
                ],
                timeout: 30
            )
            stateLock.lock()
            initialized = true
            stateLock.unlock()
        } catch {
            let message = (error as? ACPError)?.message ?? error.localizedDescription
            stopProcess(failMessage: "dsh 初始化失败")
            throw ACPError(message, retryable: true)
        }
    }

    private func startProcess() throws {
        guard let executable = Shell.which(command) else {
            throw ACPError("找不到可执行文件：\(command)", retryable: true)
        }
        try? FileManager.default.createDirectory(atPath: PathUtil.parent(logPath), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        let log: FileHandle
        do {
            log = try FileHandle(forWritingTo: URL(fileURLWithPath: logPath))
            try log.seekToEnd()
        } catch {
            throw ACPError("无法写 dsh 日志 \(logPath)：\(error.localizedDescription)", retryable: true)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workDirectory)
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = Shell.searchDirectories.joined(separator: ":")
        environment["LANG"] = "en_US.UTF-8"
        environment["LC_ALL"] = "en_US.UTF-8"
        process.environment = environment

        let output = Pipe()
        let input = Pipe()
        // dsh 意外退出后再写 stdin 会收到 SIGPIPE，默认动作是杀掉整个 App；改成让写入返回 EPIPE。
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardOutput = output
        process.standardError = log
        process.standardInput = input

        stateLock.lock()
        generation += 1
        let childGeneration = generation
        self.process = process
        stdoutPipe = output
        stdinPipe = input
        stdinHandle = input.fileHandleForWriting
        logHandle = log
        initialized = false
        stateLock.unlock()

        do {
            try process.run()
        } catch {
            stateLock.lock()
            if generation == childGeneration {
                self.process = nil
                stdoutPipe = nil
                stdinPipe = nil
                stdinHandle = nil
                logHandle = nil
                initialized = false
            }
            stateLock.unlock()
            try? log.close()
            throw ACPError("启动 dsh 失败：\(error.localizedDescription)", retryable: true)
        }
        appendLog("dsh 已启动 pid \(process.processIdentifier)：\(executable) \(arguments.joined(separator: " "))")

        let thread = Thread { [weak self] in
            self?.readLoop(output.fileHandleForReading, generation: childGeneration)
        }
        thread.stackSize = 1 << 20
        thread.start()
        stateLock.lock()
        readThread = thread
        stateLock.unlock()
    }

    private func stopProcess(failMessage: String) {
        stateLock.lock()
        let process = self.process
        let stdin = stdinHandle
        let log = logHandle
        self.process = nil
        stdoutPipe = nil
        stdinPipe = nil
        stdinHandle = nil
        logHandle = nil
        initialized = false
        generation += 1
        let boxes = pending
        pending.removeAll()
        stateLock.unlock()

        try? stdin?.close()
        if let process, process.isRunning { process.terminate() }
        try? log?.close()
        for box in boxes.values {
            box.complete(result: nil, error: ACPError(failMessage, retryable: box.retryableOnExit))
        }
    }

    private func handleExit(generation childGeneration: Int) {
        stateLock.lock()
        guard childGeneration == generation else {
            stateLock.unlock()
            return
        }
        // shutdown 先关 stdin，读线程可能先看到 EOF，此时进程还没完全退出；
        // 只有真正退出后才能读 terminationStatus（否则 NSConcreteTask 会抛异常）。
        let status = process.map { $0.isRunning ? -1 : $0.terminationStatus } ?? -1
        let log = logHandle
        process = nil
        stdoutPipe = nil
        stdinPipe = nil
        stdinHandle = nil
        logHandle = nil
        initialized = false
        let boxes = pending
        pending.removeAll()
        stateLock.unlock()
        try? log?.close()

        let tail = logTail()
        var message = "dsh 进程已退出（退出码 \(status)）"
        if !tail.isEmpty { message += "\n日志末尾：\n" + tail }
        for box in boxes.values {
            box.complete(result: nil, error: ACPError(message, retryable: box.retryableOnExit))
        }
    }

    private func readLoop(_ handle: FileHandle, generation: Int) {
        var buffer = Data()
        let descriptor = handle.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard !line.isEmpty else { continue }
                handleLine(line)
            }
        }
        handleExit(generation: generation)
    }

    private func handleLine(_ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            appendLog("无法解析 dsh 输出：\(String(decoding: data.prefix(500), as: UTF8.self))")
            return
        }
        let method = object["method"] as? String
        let requestID = integerID(object["id"])

        if method == nil, let requestID {
            finish(id: requestID, object: object)
            return
        }
        guard let method else { return }

        if method == "session/update" {
            guard let params = object["params"] as? [String: Any],
                  let sessionID = params["sessionId"] as? String,
                  let update = params["update"] as? [String: Any],
                  update["sessionUpdate"] as? String == "agent_message_chunk",
                  let content = update["content"] as? [String: Any],
                  content["type"] as? String == "text",
                  let text = content["text"] as? String else { return }
            stateLock.lock()
            sessionText[sessionID, default: ""] += text
            stateLock.unlock()
            return
        }

        // agent 反过来发的请求：一律拒绝，保证它不能执行工具。
        if let id = object["id"] {
            if method == "session/request_permission" {
                reply(id: id, result: ["outcome": ["outcome": "cancelled"]])
            } else {
                reply(id: id, error: ["code": -32601, "message": "not supported"])
            }
        }
    }

    // MARK: - JSON-RPC

    private func request(
        _ method: String,
        params: [String: Any],
        timeout: TimeInterval,
        cancelSession: String? = nil
    ) throws -> [String: Any] {
        let id = nextRequestID()
        let box = ResponseBox()
        box.retryableOnExit = method != "session/prompt"
        stateLock.lock()
        pending[id] = box
        stateLock.unlock()

        do {
            try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        } catch {
            stateLock.lock()
            pending.removeValue(forKey: id)
            stateLock.unlock()
            throw error
        }

        if !box.wait(until: Date().addingTimeInterval(timeout)) {
            stateLock.lock()
            pending.removeValue(forKey: id)
            stateLock.unlock()
            if let cancelSession {
                try? send(["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": cancelSession]])
            }
            throw ACPError("AI 分析超时（\(Int(timeout)) 秒）", retryable: false)
        }
        if let error = box.error { throw error }
        guard let response = box.result else {
            throw ACPError("dsh 返回了空响应", retryable: false)
        }
        if let error = response["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "未知错误"
            throw ACPError("dsh 返回错误：\(message)", retryable: false)
        }
        return response["result"] as? [String: Any] ?? [:]
    }

    private func send(_ message: [String: Any]) throws {
        let data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: message)
        } catch {
            throw ACPError("无法编码 JSON-RPC 消息：\(error.localizedDescription)", retryable: false)
        }
        var line = data
        line.append(0x0A)

        stateLock.lock()
        let stdin = stdinHandle
        let running = process?.isRunning == true
        stateLock.unlock()
        guard running, let stdin else {
            throw ACPError("dsh 进程未运行", retryable: true)
        }

        writeLock.lock()
        do {
            try stdin.write(contentsOf: line)
        } catch {
            writeLock.unlock()
            throw ACPError("写入 dsh 失败：\(error.localizedDescription)", retryable: true)
        }
        writeLock.unlock()
    }

    private func reply(id: Any, result: [String: Any]? = nil, error: [String: Any]? = nil) {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": id]
        if let result {
            message["result"] = result
        } else {
            message["error"] = error ?? ["code": -32601, "message": "not supported"]
        }
        try? send(message)
    }

    private func finish(id: Int, object: [String: Any]) {
        stateLock.lock()
        let box = pending.removeValue(forKey: id)
        stateLock.unlock()
        box?.complete(result: object, error: nil)
    }

    private func nextRequestID() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        let id = nextID
        nextID += 1
        return id
    }

    private func integerID(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        return nil
    }

    // MARK: - 日志

    private func appendLog(_ text: String) {
        let line = "[\(AITime.string(Date()))] \(text)\n"
        guard let data = line.data(using: .utf8) else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    private func logTail() -> String {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: logPath)) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > 64 * 1024 ? size - 64 * 1024 : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return "" }
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .newlines) }
            .filter { !$0.hasPrefix("    at ") }
        guard !lines.isEmpty else { return "" }
        return lines.suffix(20).joined(separator: "\n")
    }
}
