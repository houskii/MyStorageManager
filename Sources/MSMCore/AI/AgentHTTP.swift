import Foundation

public enum AgentAPI: String, Codable, CaseIterable, Sendable {
    case chatCompletions, responses, anthropic, gemini

    public var title: String {
        switch self {
        case .chatCompletions: "OpenAI Chat Completions"
        case .responses: "OpenAI Responses"
        case .anthropic: "Anthropic Messages"
        case .gemini: "Gemini generateContent"
        }
    }

    public var defaultBaseURL: String {
        switch self {
        case .chatCompletions, .responses: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta"
        }
    }

    public var defaultKeyEnv: String {
        switch self {
        case .chatCompletions, .responses: "OPENAI_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        case .gemini: "GEMINI_API_KEY"
        }
    }

    /// 仅列出预设模型共同支持的级别。空字符串表示不发送该参数。
    public var efforts: [String] {
        switch self {
        case .chatCompletions, .responses: ["none", "low", "medium", "high", "xhigh"]
        case .anthropic: ["low", "medium", "high", "max"]
        case .gemini: ["minimal", "low", "medium", "high"]
        }
    }

    public func efforts(baseURL: String) -> [String] {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard self != .gemini, URLComponents(string: base)?.host?.lowercased() == Self.deepSeekHost else {
            return efforts
        }
        return ["low", "high", "max", "none"]
    }

    fileprivate static let deepSeekHost = "api.deepseek.com"

    public var models: [String] {
        switch self {
        case .chatCompletions, .responses: ["gpt-5.4-mini", "gpt-5.4"]
        case .anthropic: ["claude-sonnet-4-6", "claude-opus-4-6", "claude-opus-4-7"]
        case .gemini: ["gemini-3.1-flash-lite", "gemini-3-flash-preview"]
        }
    }
}

/// 单次纯文本请求。上层负责生成脱敏摘要，这里不读取文件或执行工具。
public enum AgentHTTP {
    private typealias Object = [String: Any]

    /// 校验地址、模型与强度，无网络访问，不需要在 GUI 进程里已存在对应的环境变量。
    public static func validateProfile(_ config: AIConfig) throws {
        var copy = config
        if copy.apiKey.isEmpty { copy.apiKey = "validation" }
        _ = try makeRequest("", config: copy, api: copy.api, environment: [:])
    }

    public static func complete(_ prompt: String, config: AIConfig, api: AgentAPI) async throws -> String {
        let request = try makeRequest(prompt, config: config, api: api)
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForResource = request.timeoutInterval
        settings.urlCredentialStorage = nil
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        let session = URLSession(configuration: settings)
        defer { session.finishTasksAndInvalidate() }
        return try await execute(request, api: api) {
            try await session.data(for: $0, delegate: NoRedirect())
        }
    }

    // 307/308 可能把提示词和自定义密钥头一起转发到另一台服务器。
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func makeRequest(_ prompt: String, config: AIConfig, api: AgentAPI,
                            environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URLRequest {
        let trim = CharacterSet.whitespacesAndNewlines
        let base = config.baseURL.trimmingCharacters(in: trim)
        guard var parts = URLComponents(string: base, encodingInvalidCharacters: false),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443) else {
            throw MSMError("AI 接口地址无效，请填写不含凭据、查询参数和片段的 Base URL")
        }
        let local = ["localhost", "127.0.0.1", "[::1]"].contains(host)
        let scheme = parts.scheme?.lowercased()
        guard scheme == "https" || (local && scheme == "http") else {
            throw MSMError("远程 AI 接口必须使用 HTTPS，仅本机允许 HTTP")
        }
        guard config.timeoutSeconds > 0 else { throw MSMError("AI 请求超时秒数必须大于零") }
        let model = config.model.trimmingCharacters(in: trim)
        guard !model.isEmpty, model.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw MSMError("请填写有效的模型名称")
        }
        let effort = config.effort.trimmingCharacters(in: trim).lowercased()
        guard effort.isEmpty || api.efforts(baseURL: base).contains(effort) else {
            throw MSMError("当前 AI 接口不支持此推理强度，请重新选择或使用默认值")
        }

        let direct = config.apiKey.trimmingCharacters(in: trim)
        let name = config.apiKeyEnv.trimmingCharacters(in: trim)
        let key = direct.isEmpty ? (environment[name] ?? "").trimmingCharacters(in: trim) : direct
        guard local || !key.isEmpty else { throw MSMError("未找到 API Key，请检查密钥或环境变量设置") }
        guard key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw MSMError("API Key 含有无效字符")
        }

        let path: String
        let auth: (name: String, value: String)
        let messages = [["role": "user", "content": prompt]]
        // DeepSeek 的 Chat 和 Messages 接口用独立开关关闭思考，Responses 直接接受 none。
        let deepSeek = host == AgentAPI.deepSeekHost
        let separateToggle = deepSeek && (api == .chatCompletions || api == .anthropic)
        let hasEffort = !effort.isEmpty && !(separateToggle && effort == "none")
        var body: Object
        switch api {
        case .chatCompletions:
            path = "chat/completions"
            auth = ("Authorization", "Bearer \(key)")
            body = ["model": model, "messages": messages]
            if hasEffort { body["reasoning_effort"] = effort }
        case .responses:
            path = "responses"
            auth = ("Authorization", "Bearer \(key)")
            body = ["model": model, "input": prompt]
            if !deepSeek { body["store"] = false }
            if hasEffort { body["reasoning"] = ["effort": effort] }
        case .anthropic:
            path = "messages"
            auth = ("x-api-key", key)
            body = ["model": model, "max_tokens": 8192, "messages": messages]
            if hasEffort { body["output_config"] = ["effort": effort] }
        case .gemini:
            // Gemini 将模型名放在 URL 单个路径段，兼容模型列表返回的 models/ 前缀。
            let id = model.hasPrefix("models/") ? String(model.dropFirst(7)) : model
            guard id.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9._-]*/#) != nil else {
                throw MSMError("Gemini 模型名称无效")
            }
            path = "models/\(id):generateContent"
            auth = ("x-goog-api-key", key)
            body = ["contents": [["role": "user", "parts": [["text": prompt]]]]]
            if hasEffort {
                guard !id.hasPrefix("gemini-2."), !(id.contains("-pro") && effort == "minimal") else {
                    throw MSMError("此 Gemini 模型不支持该思考级别，请使用默认值")
                }
                body["generationConfig"] = ["thinkingConfig": ["thinkingLevel": effort.uppercased()]]
            }
        }

        if separateToggle && !effort.isEmpty {
            body["thinking"] = ["type": effort == "none" ? "disabled" : "enabled"]
        }
        var prefix = parts.percentEncodedPath
        while prefix.hasSuffix("/") { prefix.removeLast() }
        if api == .anthropic && deepSeek && prefix == "/anthropic" { prefix += "/v1" }
        parts.percentEncodedPath = prefix + "/" + path
        guard let url = parts.url else { throw MSMError("AI 接口地址无效") }
        var request = URLRequest(url: url, timeoutInterval: TimeInterval(config.timeoutSeconds))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { request.setValue(auth.value, forHTTPHeaderField: auth.name) }
        if api == .anthropic { request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    static func execute(_ request: URLRequest, api: AgentAPI,
                        send: (URLRequest) async throws -> (Data, URLResponse)) async throws -> String {
        let data: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            (data, response) = try await send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch URLError.cancelled {
            throw CancellationError()
        } catch URLError.timedOut {
            throw MSMError("AI 接口请求超时")
        } catch {
            // 底层错误可能包含带凭据的 URL，响应正文也可能回显密钥和用户数据。
            throw MSMError("无法连接 AI 接口，请检查网络和接口地址")
        }
        guard let http = response as? HTTPURLResponse else { throw MSMError("AI 接口响应无效") }
        guard (200..<300).contains(http.statusCode) else {
            throw MSMError("AI 接口 HTTP \(http.statusCode)")
        }
        return try parse(data, api: api)
    }

    private static func parse(_ data: Data, api: AgentAPI) throws -> String {
        guard let reply = try? JSONSerialization.jsonObject(with: data) as? Object,
              reply["error"] == nil || reply["error"] is NSNull else {
            throw MSMError("AI 接口未返回有效结果")
        }
        // 部分兼容网关省略结束标志。若有标志，避免把截断的回答当作完整建议。
        func checkFinish(_ value: Any?, allowed: String...) throws {
            if let reason = value as? String, !allowed.contains(reason) {
                throw MSMError("AI 接口未完成回答")
            }
        }
        let text: String
        switch api {
        case .chatCompletions:
            let choice = (reply["choices"] as? [Object])?.first
            try checkFinish(choice?["finish_reason"], allowed: "stop")
            let message = choice?["message"] as? Object
            let content = message?["content"]
            text = content as? String ?? joinedText(content as? [Object] ?? [], type: "text")
        case .responses:
            try checkFinish(reply["status"], allowed: "completed")
            let output = reply["output"] as? [Object] ?? []
            let messages = output.filter { $0["type"] as? String == "message" }
            let blocks = messages.flatMap { $0["content"] as? [Object] ?? [] }
            text = blocks.isEmpty ? (reply["output_text"] as? String ?? "") : joinedText(blocks, type: "output_text")
        case .anthropic:
            try checkFinish(reply["stop_reason"], allowed: "end_turn", "stop_sequence")
            text = joinedText(reply["content"] as? [Object] ?? [], type: "text")
        case .gemini:
            let candidate = (reply["candidates"] as? [Object])?.first
            try checkFinish(candidate?["finishReason"], allowed: "STOP")
            let content = candidate?["content"] as? Object
            let parts = content?["parts"] as? [Object] ?? []
            text = parts.compactMap { $0["thought"] as? Bool == true ? nil : $0["text"] as? String }.joined()
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MSMError("AI 接口没有返回回答文本")
        }
        return text
    }

    private static func joinedText(_ blocks: [Object], type: String) -> String {
        blocks.compactMap { $0["type"] as? String == type ? $0["text"] as? String : nil }.joined()
    }
}
