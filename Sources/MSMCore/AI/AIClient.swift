import Foundation

/// 按配置调用命令行或 OpenAI 兼容接口。只负责把提示词发出去、把文本拿回来。
public struct AIClient: Sendable {
    let config: AIConfig
    let workDirectory: String

    public init(config: AIConfig, workDirectory: String) {
        self.config = config
        self.workDirectory = workDirectory
    }

    public func complete(_ prompt: String) async throws -> String {
        try? FileManager.default.createDirectory(atPath: workDirectory, withIntermediateDirectories: true)
        switch config.backend {
        case .acp:
            let client = AIAnalysisService.sharedACPClient(config: config, workDirectory: workDirectory)
            return try await client.ask(prompt, model: config.acpModel, timeout: TimeInterval(config.timeoutSeconds))
        case .command:
            return try await completeWithCommand(prompt)
        case .openAI:
            return try await completeWithOpenAI(prompt)
        }
    }

    private func completeWithCommand(_ prompt: String) async throws -> String {
        let config = config
        let workDirectory = workDirectory
        let result = await Task.detached {
            Shell.run(
                config.command,
                config.arguments,
                cwd: workDirectory,
                environment: ["LC_ALL": "en_US.UTF-8", "LANG": "en_US.UTF-8"],
                stdin: Data(prompt.utf8),
                timeout: TimeInterval(config.timeoutSeconds)
            )
        }.value

        if result.timedOut {
            throw MSMError("AI 命令超时（\(config.timeoutSeconds) 秒）\(stderrSuffix(result))")
        }
        guard result.status == 0 else {
            throw MSMError("AI 命令退出码 \(result.status)\(stderrSuffix(result))")
        }
        let output = result.output
        guard !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MSMError("AI 命令没有输出\(stderrSuffix(result))")
        }
        return output
    }

    /// stderr 的最后 20 行；去掉以四个空格 + "at " 开头的堆栈行。
    private func stderrSuffix(_ result: ProcessResult) -> String {
        let lines = result.errorOutput
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0).trimmingCharacters(in: .newlines) }
            .filter { !$0.hasPrefix("    at ") }
        guard !lines.isEmpty else { return "" }
        return "\nstderr：\n" + lines.suffix(20).joined(separator: "\n")
    }

    private func completeWithOpenAI(_ prompt: String) async throws -> String {
        var base = config.baseURL
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/chat/completions") else {
            throw MSMError("AI 接口地址无效：\(config.baseURL)")
        }

        struct Message: Encodable { var role: String; var content: String }
        struct Body: Encodable { var model: String; var temperature: Double; var messages: [Message] }
        let body = Body(model: config.model, temperature: 0.2, messages: [Message(role: "user", content: prompt)])

        var request = URLRequest(url: url, timeoutInterval: TimeInterval(config.timeoutSeconds))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let key = config.apiKey.isEmpty
            ? (ProcessInfo.processInfo.environment[config.apiKeyEnv] ?? "")
            : config.apiKey
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw MSMError("AI 接口返回了无法识别的响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let preview = String(String(decoding: data, as: UTF8.self).prefix(500))
            throw MSMError("AI 接口 HTTP \(http.statusCode)：\(preview)")
        }

        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { var content: String }
                var message: Message
            }
            var choices: [Choice]
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let content = reply.choices.first?.message.content, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MSMError("AI 接口返回里没有 choices[0].message.content")
        }
        return content
    }
}
