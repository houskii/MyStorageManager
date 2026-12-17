import Foundation
import Testing
@testable import MSMCore

struct AgentProfilesTests {
    @Test func discoveryChecksExecutabilityWithoutRunningPrograms() throws {
        let fx = try Fixture()
        let fm = FileManager.default
        let bin = fx.dataDir + "/.local/bin"
        try fm.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let marker = fx.dataDir + "/ran"
        for name in ["codex", "claude", "trae-cli", "dsh", "agy"] {
            try Data("#!/bin/sh\ntouch '\(marker)'".utf8).write(to: URL(fileURLWithPath: bin + "/" + name))
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/" + name)
        }
        try fm.createDirectory(atPath: bin + "/traecli", withIntermediateDirectories: false)
        let found = AgentDiscovery.find(home: fx.dataDir, path: "")
        #expect(found.count == 5)
        #expect(found[.trae] == bin + "/trae-cli")
        #expect(found[.dsh] == bin + "/dsh")
        #expect(!fm.fileExists(atPath: marker))
        #expect(AgentDiscovery.recommend(found, current: AgentKind.claude.preset()) == .claude)
        #expect(AgentDiscovery.recommend([.agy: "/test"], current: AIConfig()) == .agy)
        #expect(AgentDiscovery.recommend([:], current: AIConfig()) == nil)
    }

    @Test func eachToolUsesItsOwnFlagsAndTransport() throws {
        for kind in [AgentKind.codex, .trae] {
            var cli = kind.preset(backend: .command)
            cli.model = "some-model"
            cli.effort = "high"
            #expect(try cli.commandArguments().suffix(5) == ["--model", "some-model", "-c", "model_reasoning_effort=\"high\"", "-"])
            cli.effort = "wrong"
            #expect(throws: MSMError.self) { try cli.commandArguments() }
        }
        for kind in [AgentKind.claude, .agy] {
            var cli = kind.preset()
            cli.model = "test"
            cli.effort = "high"
            #expect(try cli.commandArguments().suffix(4) == ["--model", "test", "--effort", "high"])
        }
        #expect(AgentKind.claude.preset().arguments.last == "")
        #expect(AgentKind.trae.preset().acpArguments.prefix(2) == ["acp", "serve"])
        #expect(AgentKind.dsh.preset().acpArguments == ["--profile", "acp"])
        #expect(AgentKind.codex.preset(backend: .openAI).api == .responses)
        #expect(AgentKind.claude.preset(backend: .openAI).api == .anthropic)
        #expect(AgentKind.trae.preset(backend: .openAI).baseURL.isEmpty)
        #expect(AgentKind.agy.preset(backend: .openAI).api == .gemini)
        #expect(AgentKind.dsh.preset(backend: .openAI).effortChoices.contains("max"))
    }

    @Test func profilesRemainSeparateAndOldCommandsDoNotGetExtraArguments() throws {
        let fx = try Fixture()
        let paths = AppPaths(root: fx.dataDir)
        var app = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"ai":{"backend":"command","command":"mytool","arguments":["old"]}}"#.utf8))
        #expect(try app.ai.commandArguments() == ["old"])
        #expect(app.ai.kind == .custom)
        app.patrol.autoAI = true
        var first = AgentKind.claude.preset(backend: .openAI)
        first.apiKey = "fixture-only"
        app.selectAgent(first)
        #expect(!app.patrol.autoAI)
        app.patrol.autoAI = true
        first.model = "other"
        app.selectAgent(first)
        #expect(app.patrol.autoAI)
        let second = AgentKind.claude.preset(backend: .openAI, api: .responses)
        app.selectAgent(second)
        #expect(!app.patrol.autoAI)
        try app.save(to: paths)
        let loaded = AppConfig.load(from: paths)
        #expect(loaded.ai == second)
        #expect(loaded.ai.apiKey.isEmpty)
        #expect(loaded.savedAgents[first.profileKey] == first)
        let attrs = try FileManager.default.attributesOfItem(atPath: paths.config)
        #expect(attrs[.posixPermissions] as? Int == 0o600)
    }

    @Test func customArgumentsDoNotGoThroughShell() throws {
        var cli = AgentKind.custom.preset(backend: .command)
        cli.arguments = ["--model={model}", "--level", "{effort}", ""]
        cli.model = "name with spaces"
        cli.effort = "deep"
        #expect(try cli.commandArguments() == ["--model=name with spaces", "--level", "deep", ""])
        cli.arguments = []
        #expect(throws: MSMError.self) { try cli.commandArguments() }
    }

    @Test func claudeAndAgyReadTheirOwnEnvelopes() async throws {
        let fx = try Fixture()
        for kind in [AgentKind.claude, .agy] {
            var cli = kind.preset(path: "/bin/sh")
            let reply = kind == .claude ? #"{"result":"ok"}"# : #"{"event":"result","result":{"response":"ok"}}"#
            cli.arguments = ["-c", "cat >input; printf '%s\\n' '\(reply)'", "mock"] + cli.arguments
            let text = try await AIClient(config: cli, workDirectory: fx.dataDir).complete("两行\ninput")
            #expect(text == "ok")
            let data = try Data(contentsOf: URL(fileURLWithPath: fx.dataDir + "/input"))
            if kind == .agy {
                let msg = try JSONSerialization.jsonObject(with: data) as? [String:Any]
                #expect((msg?["message"] as? [String:String])?["content"] == "两行\ninput")
            } else {
                #expect(String(decoding: data, as: UTF8.self) == "两行\ninput")
            }
        }
    }
}
