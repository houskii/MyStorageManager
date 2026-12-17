import Darwin
import Foundation

/// 常驻的 Agent Client Protocol 客户端。
///
/// stdin/stdout 上每行一个 JSON-RPC 2.0 消息。一个客户端对应一个 ACP 进程：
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
        let method: String
        let sessionID: String?

        init(method: String, sessionID: String?) {
            self.method = method
            self.sessionID = sessionID
        }

        let condition = NSCondition()
        var result: [String: Any]?
        var error: ACPError?
        var finished = false
        /// 进程在这次请求等待期间退出时，是否属于可以重试的启动/写入阶段。
        var retryableOnExit: Bool { method != "session/prompt" }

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
    private var sessions: [String: Session] = [:]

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

    /// 空值保留本次会话的默认设置。显式指定的值无法应用时，不发送提示词。
    public func ask(_ prompt: String, model: String, effort: String = "", timeout: TimeInterval) async throws -> String {
        try await withSession(timeout: timeout) { [self] id in
            try configure(id, model: model, effort: effort, timeout: timeout)
            return try sendPrompt(prompt, sessionID: id, timeout: timeout)
        }
    }

    /// 只创建临时会话，返回可原样传给 ask 的值，不发起推理。
    public func choices(timeout: TimeInterval) async throws -> (models: [String], efforts: [String]) {
        try await withSession(timeout: timeout) { [self] id in
            let session = try snapshot(id)
            return (session.option(.model)?.choices ?? [], session.option(.effort)?.choices ?? [])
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
        stopProcess(failMessage: "\(command) 进程已关闭")
    }

    // MARK: - 会话

    private enum Setting: String {
        case model = "模型"
        case effort = "推理强度"

        static func identify(_ text: Any?) -> Setting? {
            guard let text = text as? String else { return nil }
            switch text.lowercased().filter({ $0.isLetter || $0.isNumber }) {
            case "model", "modelid", "modelname", "模型": return .model
            case "effort", "reasoning", "thinking", "reasoningeffort", "modelreasoningeffort",
                 "reasoninglevel", "thoughtlevel", "thinkinglevel", "thinkingeffort", "推理强度": return .effort
            default: return nil
            }
        }
    }

    private struct Option {
        // 旧版 models.availableModels 使用 session/set_model，没有 configId。
        let configID: String?
        let current: String?
        let values: [String]?

        var choices: [String] {
            if let values { return values }
            if let current, !current.isEmpty { return [current] }
            return []
        }

        static func values(in items: [Any], key: String = "value") -> [String] {
            var values: [String] = []
            var seen = Set<String>()
            for item in items {
                let object = item as? [String: Any]
                if let group = object?["options"] as? [Any] {
                    for value in self.values(in: group, key: key) where seen.insert(value).inserted {
                        values.append(value)
                    }
                } else if let value = (object?[key] ?? item) as? String, !value.isEmpty, seen.insert(value).inserted {
                    values.append(value)
                }
            }
            return values
        }
    }

    private struct Session {
        var text: String?
        var options: [[String: Any]] {
            didSet { revision += 1 }
        }
        var revision = 0
        let legacyModels: [String: Any]?

        init(_ result: [String: Any]) {
            options = result["configOptions"] as? [[String: Any]] ?? []
            legacyModels = result["models"] as? [String: Any]
        }

        func option(_ setting: Setting) -> Option? {
            for entry in options {
                guard let id = entry["id"] as? String, !id.isEmpty,
                      (entry["type"] as? String ?? "select") == "select",
                      entry["category"] as? String != "mode", id != "mode" else { continue }
                let kind = Setting.identify(entry["category"]) ?? Setting.identify(id) ?? Setting.identify(entry["name"])
                guard kind == setting else { continue }
                return Option(configID: id, current: entry["currentValue"] as? String,
                              values: (entry["options"] as? [Any]).map { Option.values(in: $0) })
            }
            guard setting == .model, let legacyModels else { return nil }
            return Option(configID: nil, current: legacyModels["currentModelId"] as? String,
                          values: (legacyModels["availableModels"] as? [Any]).map { Option.values(in: $0, key: "modelId") })
        }
    }

    private func withSession<T>(timeout: TimeInterval, body: @escaping (String) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                continuation.resume(with: Result { try performSession(timeout: timeout, body: body) })
            }
        }
    }

    private func performSession<T>(timeout: TimeInterval, body: (String) throws -> T) throws -> T {
        var retried = false
        while true {
            do {
                try ensureStarted(timeout: timeout)
                let result = try request("session/new", params: ["cwd": workDirectory, "mcpServers": []], timeout: timeout)
                guard let id = result["sessionId"] as? String, !id.isEmpty else {
                    throw ACPError("\(command) 没有返回 sessionId", retryable: false)
                }
                defer {
                    stateLock.lock()
                    sessions.removeValue(forKey: id)
                    stateLock.unlock()
                    _ = try? request("session/close", params: ["sessionId": id], timeout: min(5, timeout))
                }
                return try body(id)
            } catch let error as ACPError where error.retryable && !retried {
                // 只在启动或写入失败时重试一次；已经发出去的 prompt 不重试。
                retried = true
                appendLog("启动/写入失败，重试一次：\(error.message)")
                stopProcess(failMessage: "\(command) 进程已退出")
            } catch let error as ACPError {
                throw MSMError(error.message)
            }
        }
    }

    private func snapshot(_ id: String) throws -> Session {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let session = sessions[id] else {
            throw ACPError("\(command) 会话已关闭", retryable: false)
        }
        return session
    }

    private func configure(_ id: String, model: String, effort: String, timeout: TimeInterval) throws {
        // 切换模型后，推理强度的选项、标识符或默认值都可能变化。
        var applied: [Setting: String] = [:]
        for (setting, raw) in [(Setting.model, model), (.effort, effort)] {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let before = try snapshot(id)
            let label = "\(setting.rawValue)「\(value)」"
            guard let option = before.option(setting) else {
                throw ACPError("\(command) 不支持设置\(label)，请留空以使用默认值", retryable: false)
            }
            applied[setting] = value
            if option.current == value { continue }
            if let values = option.values, !values.contains(value) {
                throw ACPError("\(command) 不支持\(label)，请从可用选项中选择或留空", retryable: false)
            }
            do {
                if let configID = option.configID {
                    _ = try request("session/set_config_option", params: [
                        "sessionId": id, "configId": configID, "value": value,
                    ], timeout: timeout)
                } else {
                    _ = try request("session/set_model", params: ["sessionId": id, "modelId": value], timeout: timeout)
                }
            } catch let error as ACPError {
                throw ACPError("设置\(label)失败：\(error.message)", retryable: error.retryable)
            }
            // 旧实现可能只返回 {}。收到新配置时，检查已指定的值有没有被忽略或重置。
            let after = try snapshot(id)
            guard after.revision != before.revision else { continue }
            for (key, expected) in applied {
                guard let updated = after.option(key), updated.configID != nil,
                      let actual = updated.current, actual != expected else { continue }
                throw ACPError("\(command) 未应用\(key.rawValue)「\(expected)」，实际为「\(actual)」", retryable: false)
            }
        }
    }

    private func sendPrompt(_ prompt: String, sessionID: String, timeout: TimeInterval) throws -> String {
        stateLock.lock()
        sessions[sessionID]?.text = ""
        stateLock.unlock()

        let response = try request(
            "session/prompt",
            params: ["sessionId": sessionID, "prompt": [["type": "text", "text": prompt]]],
            timeout: timeout,
            cancelSession: sessionID
        )
        let text = try snapshot(sessionID).text ?? ""
        let stopReason = response["stopReason"] as? String
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, stopReason != "end_turn" {
            throw ACPError("\(command) 没有返回内容（stopReason：\(stopReason ?? "无")）", retryable: false)
        }
        return text
    }

    // MARK: - 进程生命周期

    private func ensureStarted(timeout: TimeInterval = 30) throws {
        startLock.lock()
        defer { startLock.unlock() }

        stateLock.lock()
        let ready = initialized && process?.isRunning == true
        stateLock.unlock()
        if ready { return }

        stopProcess(failMessage: "\(command) 进程已退出")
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
                timeout: min(30, timeout)
            )
            stateLock.lock()
            initialized = true
            stateLock.unlock()
        } catch {
            let message = (error as? ACPError)?.message ?? error.localizedDescription
            stopProcess(failMessage: "\(command) 初始化失败")
            throw ACPError(message, retryable: (error as? ACPError)?.retryable ?? true)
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
            throw ACPError("无法写 \(command) 日志 \(logPath)：\(error.localizedDescription)", retryable: true)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workDirectory)
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = Shell.agentSearchPath(executable)
        environment["LANG"] = "en_US.UTF-8"
        environment["LC_ALL"] = "en_US.UTF-8"
        process.environment = environment

        let output = Pipe()
        let input = Pipe()
        // 子进程意外退出后再写 stdin 会收到 SIGPIPE，默认动作是杀掉整个 App；改成让写入返回 EPIPE。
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
            throw ACPError("启动 \(command) 失败：\(error.localizedDescription)", retryable: true)
        }
        appendLog("\(command) 已启动 pid \(process.processIdentifier)：\(executable) \(arguments.joined(separator: " "))")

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
        var message = "\(command) 进程已退出（退出码 \(status)）"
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
            appendLog("无法解析 \(command) 输出：\(String(decoding: data.prefix(500), as: UTF8.self))")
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
                  let update = params["update"] as? [String: Any] else { return }
            stateLock.lock()
            defer { stateLock.unlock() }
            switch update["sessionUpdate"] as? String {
            case "agent_message_chunk":
                if let content = update["content"] as? [String: Any],
                   content["type"] as? String == "text", let text = content["text"] as? String {
                    sessions[sessionID]?.text?.append(text)
                }
            case "config_option_update":
                if let options = update["configOptions"] as? [[String: Any]] {
                    sessions[sessionID]?.options = options
                }
            default: break
            }
            return
        }

        // agent 反过来发的请求：一律拒绝，不授予权限或提供文件、终端操作。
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
        let box = ResponseBox(method: method, sessionID: params["sessionId"] as? String)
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
            throw ACPError("\(command) 返回了空响应", retryable: false)
        }
        if let error = response["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "未知错误"
            throw ACPError("\(command) 返回错误：\(message)", retryable: false)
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
            throw ACPError("\(command) 进程未运行", retryable: true)
        }

        writeLock.lock()
        do {
            try stdin.write(contentsOf: line)
        } catch {
            writeLock.unlock()
            throw ACPError("写入 \(command) 失败：\(error.localizedDescription)", retryable: true)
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
        // 与 session/update 在读线程上按到达顺序更新，避免并发会话或后续通知覆盖彼此。
        if let box, let result = object["result"] as? [String: Any] {
            if box.method == "session/new", let id = result["sessionId"] as? String, !id.isEmpty {
                sessions[id] = Session(result)
            } else if let id = box.sessionID, let options = result["configOptions"] as? [[String: Any]] {
                sessions[id]?.options = options
            }
        }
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
