import Darwin
import Foundation

/// 每次发现模型或分析各启动一个 app-server，不复用会话。
public enum CodexRPC {
    private typealias JSON = [String: Any]

    public static func choices(config: AIConfig, workDirectory: String) async throws -> [String: [String]] {
        try await run(config, workDirectory) { rpc in
            var models: [String: [String]] = [:]
            var params: JSON = ["includeHidden": false]
            var cursors = Set<String>()
            while true {
                let page = try rpc.request("model/list", params)
                guard let entries = page["data"] as? [JSON] else { throw MSMError("Codex 模型列表格式错误") }
                for entry in entries where entry["hidden"] as? Bool != true {
                    guard let id = entry["id"] as? String ?? entry["model"] as? String, !id.isEmpty else { continue }
                    let options = entry["supportedReasoningEfforts"] as? [JSON] ?? []
                    models[id] = options.compactMap { $0["reasoningEffort"] as? String }
                }
                guard let next = page["nextCursor"] as? String, !next.isEmpty else { return models }
                guard cursors.insert(next).inserted else { throw MSMError("Codex 模型列表分页重复") }
                params["cursor"] = next
            }
        }
    }

    public static func complete(_ prompt: String, config: AIConfig, workDirectory: String) async throws -> String {
        try await run(config, workDirectory) { rpc in
            var start: JSON = [
                "cwd": workDirectory, "ephemeral": true, "sandbox": "read-only",
                "approvalPolicy": "never", "approvalsReviewer": "user",
            ]
            if !config.model.isEmpty { start["model"] = config.model }
            let result = try rpc.request("thread/start", start)
            guard let thread = result["thread"] as? JSON, let threadID = thread["id"] as? String else {
                throw MSMError("Codex 没有返回会话 ID")
            }
            if thread["ephemeral"] as? Bool == false ||
                (result["approvalPolicy"] as? String).map({ $0 != "never" }) == true ||
                (result["sandbox"] as? JSON).map({ $0["type"] as? String != "readOnly" || $0["networkAccess"] as? Bool == true }) == true {
                throw MSMError("Codex 未采用临时只读会话设置")
            }
            var params: JSON = [
                "threadId": threadID, "input": [["type": "text", "text": prompt]],
                "approvalPolicy": "never", "sandboxPolicy": ["type": "readOnly", "networkAccess": false],
            ]
            if !config.effort.isEmpty { params["effort"] = config.effort }
            let response = try rpc.request("turn/start", params)
            guard let turn = response["turn"] as? JSON, let turnID = turn["id"] as? String else {
                throw MSMError("Codex 没有返回轮次 ID")
            }
            return try rpc.answer(threadID: threadID, turnID: turnID)
        }
    }

    private static func run<T>(_ config: AIConfig, _ cwd: String, body: @escaping (Session) throws -> T) async throws -> T {
        let cancelled = Locked(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        let rpc = Session(timeout: config.timeoutSeconds, cancelled: cancelled)
                        defer { rpc.close() }
                        try rpc.open(config, cwd)
                        return try body(rpc)
                    })
                }
            }
        } onCancel: {
            cancelled.withValue { $0 = true }
        }
    }

    /// 只在一个后台队列上顺序读写。握手、分页、发送提示词和等待回答共用同一截止时间。
    private final class Session {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let deadline: ContinuousClock.Instant
        let cancelled: Locked<Bool>
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        var nextID = 0
        var earlyEvents: [JSON] = []

        init(timeout: Int, cancelled: Locked<Bool>) {
            deadline = .now + .seconds(max(1, timeout))
            self.cancelled = cancelled
        }

        func open(_ config: AIConfig, _ cwd: String) throws {
            try checkDeadline()
            guard let path = Shell.which(config.command) else { throw MSMError("找不到可执行文件：\(config.command)") }
            try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
            process.executableURL = URL(fileURLWithPath: path)
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            process.arguments = config.arguments.isEmpty ? ["app-server", "--listen", "stdio://"] : config.arguments
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = Shell.agentSearchPath(path)
            process.environment = env
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            let fd = input.fileHandleForWriting.fileDescriptor
            guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                throw MSMError("无法初始化 Codex 管道")
            }
            try process.run()
            _ = try request("initialize", ["clientInfo": ["name": "my_storage_manager", "version": "1.0"]])
            try send(["method": "initialized", "params": JSON()])
        }

        func close() {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            if process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { [process] in
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }

        func request(_ method: String, _ params: JSON) throws -> JSON {
            nextID += 1
            try send(["id": nextID, "method": method, "params": params])
            while true {
                let message = try receive()
                if message["method"] != nil {
                    if method == "turn/start" { earlyEvents.append(message) }
                    continue
                }
                guard message["id"] as? Int == nextID else { continue }
                if let error = message["error"] as? JSON {
                    throw MSMError("Codex \(method)：\(error["message"] as? String ?? "请求失败")")
                }
                guard let result = message["result"] as? JSON else { throw MSMError("Codex \(method) 响应格式错误") }
                return result
            }
        }

        func answer(threadID: String, turnID: String) throws -> String {
            var events = earlyEvents.makeIterator()
            var text = ""
            var delta = ""
            var deltaID: String?
            func record(_ item: JSON) {
                guard item["type"] as? String == "agentMessage" else { return }
                delta = ""
                if item["phase"] as? String != "commentary", let answer = item["text"] as? String { text = answer }
            }
            while true {
                let message = try events.next() ?? receive()
                guard let params = message["params"] as? JSON, params["threadId"] as? String == threadID else { continue }
                if message["method"] as? String == "turn/completed" {
                    guard let turn = params["turn"] as? JSON, turn["id"] as? String == turnID else { continue }
                    guard turn["status"] as? String == "completed" else {
                        let error = turn["error"] as? JSON
                        throw MSMError("Codex 分析失败：\(error?["message"] as? String ?? turn["status"] as? String ?? "未知错误")")
                    }
                    for item in turn["items"] as? [JSON] ?? [] { record(item) }
                    let answer = text.isEmpty ? delta : text
                    guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw MSMError("Codex 没有返回回答")
                    }
                    return answer
                }
                guard params["turnId"] as? String == turnID else { continue }
                switch message["method"] as? String {
                case "item/completed":
                    if let item = params["item"] as? JSON { record(item) }
                case "item/agentMessage/delta":
                    let id = params["itemId"] as? String
                    if id != deltaID { deltaID = id; delta = "" }
                    delta += params["delta"] as? String ?? ""
                default: break
                }
            }
        }

        func checkDeadline() throws {
            if cancelled.withValue({ $0 }) { throw CancellationError() }
            if .now >= deadline { throw MSMError("Codex 请求超时") }
        }

        func wait(_ fd: Int32, _ events: Int32) throws {
            var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
            while true {
                try checkDeadline()
                let ready = poll(&descriptor, 1, 100)
                if ready > 0 { return }
                if ready < 0 && errno != EINTR { throw MSMError("Codex 管道异常") }
            }
        }

        func send(_ message: JSON) throws {
            var line = try JSONSerialization.data(withJSONObject: message)
            line.append(10)
            let fd = input.fileHandleForWriting.fileDescriptor
            try line.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    try wait(fd, POLLOUT)
                    let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    guard count > 0 else { throw MSMError("写入 Codex 失败") }
                    offset += count
                }
            }
        }

        func receive() throws -> JSON {
            while true {
                try checkDeadline()
                while !buffer.contains(10) {
                    let fd = output.fileHandleForReading.fileDescriptor
                    try wait(fd, POLLIN)
                    // FileHandle.read(upToCount:) 可能等待填满缓冲区，阻塞双向握手。
                    let count = Darwin.read(fd, &chunk, chunk.count)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw MSMError("Codex 在响应完成前退出") }
                    buffer.append(contentsOf: chunk.prefix(count))
                }
                let line = buffer.prefix { $0 != 10 }
                buffer.removeFirst(line.count + 1)
                if line.isEmpty { continue }
                guard let message = try JSONSerialization.jsonObject(with: line) as? JSON else {
                    throw MSMError("Codex 响应格式错误")
                }
                // 双向请求的 ID 可能与我们的请求相同。拒绝审批，不代为调用工具。
                if let method = message["method"] as? String, let id = message["id"] {
                    if method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval" {
                        try send(["id": id, "result": ["decision": "decline"]])
                    } else {
                        try send(["id": id, "error": ["code": -32601, "message": "unsupported"]])
                    }
                    continue
                }
                return message
            }
        }
    }
}
