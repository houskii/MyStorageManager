import Foundation
import Testing
@testable import MSMCore

@Suite struct ACPCompatibilityTests {
    // 不启动真实代理。记录客户端的每一步，即使请求被拒绝也能确认没有发送 prompt。
    private static let script = #"""
    import json, sys
    scenario = sys.argv[1]
    count = 0

    def send(**obj):
        print(json.dumps(dict(jsonrpc="2.0", **obj)), flush=True)

    def update(sid, kind, **payload):
        send(method="session/update", params={"sessionId": sid, "update": dict(sessionUpdate=kind, **payload)})

    def options(model="small", effort="low"):
        return [
            {"id": "mode", "name": "Model", "category": "mode", "options": [{"value": "auto"}]},
            {"id": "provider", "category": "model", "type": "select", "currentValue": model,
             "options": [{"group": "fast", "options": [{"value": "small", "name": "Small"}]},
                         {"group": "all", "options": [{"value": "large"}, {"value": "small"}]}]},
            {"id": "budget-" + model, "category": "thought_level", "currentValue": effort,
             "options": [{"value": "low"}, {"value": "high" if model == "large" else "medium"}]}
        ]

    for line in sys.stdin:
        req = json.loads(line)
        method = req.get("method")
        p = req.get("params", {})
        sid = p.get("sessionId")
        result = {}
        with open("trace", "a") as trace:
            print(method or req["id"], p.get("configId", ""), p.get("value", p.get("modelId", "")), file=trace)
        if method == "initialize":
            assert p["protocolVersion"] == 1 and not p["clientCapabilities"]["terminal"]
            assert not any(p["clientCapabilities"]["fs"].values())
            result = {"protocolVersion": 1, "agentCapabilities": {"sessionCapabilities": {"close": {}}}}
        elif method == "session/new":
            assert p["mcpServers"] == []
            count += 1
            result = {"sessionId": str(count)}
            if scenario == "dsh":
                result["configOptions"] = [{"id": "model", "currentValue": "default"}]
            elif scenario == "legacy":
                result["models"] = {"currentModelId": "a", "availableModels": [{"modelId": "a"}, {"modelId": "b"}]}
                result["configOptions"] = [{"id": "model_reasoning_effort", "options": ["min", "max"]}]
            elif scenario not in ("none", "missingEffort"):
                result["configOptions"] = options()
        elif method == "session/set_config_option":
            if scenario == "reject":
                send(id=req["id"], error={"code": -32602, "message": "provider refused"})
                continue
            if scenario == "ignored":
                result["configOptions"] = options()
            elif p["configId"] == "provider":
                if scenario == "notify":
                    update(sid, "config_option_update", configOptions=options(p["value"]))
                else:
                    result["configOptions"] = options(p["value"])
            elif p["configId"] == "budget-large":
                result["configOptions"] = options("small" if scenario == "reset" else "large", p["value"])
        elif method == "session/prompt":
            assert p["prompt"] == [{"type": "text", "text": "mock"}]
            prompt_id = req["id"]
            prompt_session = sid
            send(id="permission", method="session/request_permission", params={
                "sessionId": sid, "options": [{"kind": "allow_once", "optionId": "yes"}]})
            continue
        elif req["id"] == "permission":
            assert req["result"]["outcome"] == {"outcome": "cancelled"}
            send(id="tool", method="terminal/create", params={"sessionId": prompt_session})
            continue
        elif req["id"] == "tool":
            assert req["error"]["code"] == -32601
            update(prompt_session, "agent_message_chunk", content={"type": "text", "text": "denied"})
            send(id=prompt_id, result={"stopReason": "end_turn"})
            continue
        else:
            assert method in ("session/close", "session/set_model")
        send(id=req["id"], result=result)
    """#

    private func client(_ fixture: Fixture, _ scenario: String) throws -> ACPClient {
        let script = try fixture.write("agent.py", bytes: 0, content: Self.script)
        return ACPClient(command: "/usr/bin/python3", arguments: ["-I", script, scenario],
                         workDirectory: fixture.root, logPath: fixture.path("agent.log"))
    }

    private func trace(_ fixture: Fixture) throws -> [String] {
        try String(contentsOfFile: fixture.path("trace"), encoding: .utf8)
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    @Test(arguments: ["modern", "notify"])
    func groupedChoicesAndModelSpecificEffort(_ scenario: String) async throws {
        let fixture = try Fixture()
        let agent = try client(fixture, scenario)
        defer { agent.shutdown() }

        let choices = try await agent.choices(timeout: 3)
        #expect(choices.models == ["small", "large"])
        #expect(choices.efforts == ["low", "medium"])
        #expect(try trace(fixture) == ["initialize", "session/new", "session/close"])

        let reply = try await agent.ask("mock", model: "large", effort: "high", timeout: 3)
        #expect(reply == "denied")
        #expect(try trace(fixture) == [
            "initialize", "session/new", "session/close", "session/new",
            "session/set_config_option provider large", "session/set_config_option budget-large high",
            "session/prompt", "permission", "tool", "session/close",
        ])
    }

    @Test func dshModelIsAnOpaqueString() async throws {
        let fixture = try Fixture()
        let agent = try client(fixture, "dsh")
        defer { agent.shutdown() }
        let model = #"["deepseek-official","deepseek-flash"]"#
        let reply = try await agent.ask("mock", model: model, timeout: 3)
        #expect(reply == "denied")
        #expect(try trace(fixture).contains("session/set_config_option model " + model))
    }

    @Test func legacyModelAndEffortAlias() async throws {
        let fixture = try Fixture()
        let agent = try client(fixture, "legacy")
        defer { agent.shutdown() }
        let choices = try await agent.choices(timeout: 3)
        #expect(choices.models == ["a", "b"])
        #expect(choices.efforts == ["min", "max"])
        _ = try await agent.ask("mock", model: "b", effort: "max", timeout: 3)
        let calls = try trace(fixture)
        #expect(calls.contains("session/set_model  b"))
        #expect(calls.contains("session/set_config_option model_reasoning_effort max"))
    }

    @Test func emptySelectionsPreserveDefaults() async throws {
        let fixture = try Fixture()
        let agent = try client(fixture, "none")
        defer { agent.shutdown() }
        let choices = try await agent.choices(timeout: 3)
        #expect(choices.models.isEmpty && choices.efforts.isEmpty)
        let reply = try await agent.ask("mock", model: " ", effort: "\n", timeout: 3)
        #expect(reply == "denied")
        #expect(try !trace(fixture).contains { $0.hasPrefix("session/set") })
    }

    @Test(arguments: ["none", "invalid", "reject", "ignored", "effort", "reset", "missingEffort"])
    func invalidOverridesStopBeforePrompt(_ scenario: String) async throws {
        let fixture = try Fixture()
        let agent = try client(fixture, scenario)
        defer { agent.shutdown() }
        let model = scenario == "missingEffort" ? "" : (scenario == "invalid" ? "unknown" : "large")
        let effort = scenario == "reset" ? "high" : (scenario == "effort" || model.isEmpty ? "medium" : "")
        let failedEffort = scenario == "effort" || scenario == "missingEffort"
        do {
            _ = try await agent.ask("mock", model: model, effort: effort, timeout: 3)
            Issue.record("未拒绝无效配置")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains(failedEffort ? "推理强度" : "模型"))
            #expect(message.contains(failedEffort ? effort : model))
            if scenario == "reject" { #expect(message.contains("provider refused")) }
        }
        let calls = try trace(fixture)
        #expect(!calls.contains("session/prompt"))
        #expect(calls.last == "session/close")
    }
}
