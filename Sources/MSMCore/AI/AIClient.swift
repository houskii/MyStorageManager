import Foundation

/// 整盘巡检和单路径分析使用同一套传输逻辑。
public struct AIClient: Sendable {
    let config: AIConfig
    let workDirectory: String

    public init(config: AIConfig, workDirectory: String) {
        self.config = config.resolvedForLaunch
        self.workDirectory = workDirectory
    }

    public func complete(_ prompt: String) async throws -> String {
        try? FileManager.default.createDirectory(atPath: workDirectory, withIntermediateDirectories: true)
        switch config.backend {
        case .codexRPC:
            return try await CodexRPC.complete(prompt, config: config, workDirectory: workDirectory)
        case .acp:
            let client = AIAnalysisService.sharedACPClient(config: config, workDirectory: workDirectory)
            return try await client.ask(prompt, model: config.acpModel, effort: config.effort, timeout: TimeInterval(config.timeoutSeconds))
        case .command:
            return try await completeWithCommand(prompt)
        case .openAI:
            return try await AgentHTTP.complete(prompt, config: config, api: config.api)
        }
    }

    private func completeWithCommand(_ prompt: String) async throws -> String {
        let config = config
        let workDirectory = workDirectory
        let args = try config.commandArguments()
        let input = config.agent == .agy ? try Self.input(prompt, arguments: args) : Data(prompt.utf8)
        let result = await Task.detached {
            Shell.run(
                config.command,
                args,
                cwd: workDirectory,
                environment: ["PATH": Shell.agentSearchPath(config.command), "LC_ALL": "en_US.UTF-8", "LANG": "en_US.UTF-8"],
                stdin: input,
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
        return try Self.text(output, arguments: args, agent: config.agent)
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

    private static func option(_ name: String, _ args: [String]) -> String? {
        for (i, arg) in args.enumerated() {
            if arg == name, i + 1 < args.count { return args[i + 1] }
            if arg.hasPrefix(name + "=") { return String(arg.dropFirst(name.count + 1)) }
        }
        return nil
    }

    private static func input(_ prompt: String, arguments: [String]) throws -> Data {
        guard option("--input-format", arguments) == "stream-json" else { return Data(prompt.utf8) }
        let object: [String:Any] = ["event": "user", "message": ["content": prompt]]
        return try JSONSerialization.data(withJSONObject: object) + Data([10])
    }

    private static func text(_ output: String, arguments: [String], agent: AgentKind?) throws -> String {
        let format = option("--output-format", arguments)
        if agent == .agy, format == "stream-json" {
            for line in output.split(separator: "\n").reversed() {
                guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String:Any],
                      event["event"] as? String == "result",
                      let result = event["result"] as? [String:Any],
                      let value = result["response"] as? String, !value.isEmpty else { continue }
                return value
            }
            throw MSMError("agy 没有返回完整的结果事件")
        }
        if (agent == .claude || agent == .agy), format == "json" {
            guard let envelope = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String:Any],
                  envelope["is_error"] as? Bool != true,
                  let value = envelope[agent == .claude ? "result" : "response"] as? String, !value.isEmpty else {
                throw MSMError("Agent 没有返回有效的 JSON 答复")
            }
            return value
        }
        return output
    }

    /// 仅在用户主动点击时与本机工具握手，不发起推理。
    public func choices() async throws -> (models: [String], efforts: [String], byModel: [String:[String]]) {
        try FileManager.default.createDirectory(atPath: workDirectory, withIntermediateDirectories: true)
        var probe = config
        probe.timeoutSeconds = min(20, config.timeoutSeconds)
        switch probe.backend {
        case .codexRPC:
            let result = try await CodexRPC.choices(config: probe, workDirectory: workDirectory)
            return (result.keys.sorted(), [], result)
        case .acp:
            let client = ACPClient(command: probe.acpCommand, arguments: probe.acpArguments,
                                   workDirectory: workDirectory, logPath: PathUtil.parent(workDirectory) + "/agent-probe.log")
            defer { client.shutdown() }
            let result = try await client.choices(timeout: TimeInterval(probe.timeoutSeconds))
            return (result.models, result.efforts, [:])
        default: throw MSMError("该接入方式不支持自动获取模型")
        }
    }
}
