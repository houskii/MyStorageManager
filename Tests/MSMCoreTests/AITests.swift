import Foundation
@testable import MSMCore
import Testing

@Suite(.serialized) struct AIContextTests {
    @Test func childrenAreFilteredToTwoLayers() throws {
        let fixture = try Fixture()
        // 第一层 12 个目录：两个小于总量 5%，一个排在第 11。d01 下还有两层。
        let sizes = [12.5, 9, 7, 6, 5, 4, 3, 2, 1.5, 1.2, 0.4, 0.2]
        for (index, size) in sizes.enumerated() {
            let name = String(format: "d%02d", index + 1)
            if index == 0 {
                try fixture.write("\(name)/e1/7.bin", bytes: 7_000_000)
                try fixture.write("\(name)/e1/deep.bin", bytes: 500_000)
                try fixture.write("\(name)/e1/deep/inside.bin", bytes: 600_000)
                try fixture.write("\(name)/e2/3.bin", bytes: 3_500_000)
                try fixture.write("\(name)/e3/1.bin", bytes: 1_000_000)
                try fixture.write("\(name)/small.bin", bytes: 500_000)
            } else {
                try fixture.write("\(name)/blob.bin", bytes: Int(size * 1_000_000))
            }
        }
        // 大文件单独记录，也要作为子项出现。
        try fixture.write("large.bin", bytes: 3_000_000)

        let engine = try fixture.engine()
        let target = fixture.path("target")
        try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
        for name in (1...12).map({ String(format: "d%02d", $0) }) + ["large.bin"] {
            let from = fixture.path(name)
            let to = PathUtil.join(target, name)
            try FileManager.default.moveItem(atPath: from, toPath: to)
        }
        _ = try engine.scanner.scan(path: target)

        let node = try #require(try engine.cache.node(path: target))
        let context = try AIContextBuilder(engine: engine).build(path: target, inventory: nil)
        let threshold = Double(node.totalBytes) * 0.05

        #expect(!context.children.isEmpty)
        #expect(context.children.count <= 10)
        #expect(context.children.allSatisfy { $0.path.hasPrefix("/") })
        #expect(context.children.allSatisfy { Double($0.bytes) >= threshold })
        #expect(context.children.map(\.bytes) == context.children.map(\.bytes).sorted(by: >))
        #expect(context.children.contains { $0.path.hasSuffix("/large.bin") && !$0.isDirectory })

        let first = try #require(context.children.first { $0.path.hasSuffix("/d01") })
        let second = try #require(first.children)
        #expect(!second.isEmpty)
        #expect(second.allSatisfy { $0.children == nil || $0.children?.isEmpty == true })
        #expect(second.allSatisfy { !$0.path.hasSuffix("/deep.bin") })
        #expect(second.allSatisfy { !$0.path.hasSuffix("/deep") })
        #expect(second.contains { $0.path.hasSuffix("/e1") })
    }

    @Test func growthComparesWithPreviousSnapshot() throws {
        let fixture = try Fixture()
        try fixture.write("target/a.bin", bytes: 2_000_000)
        let engine = try fixture.engine()
        try engine.updateConfig { $0.snapshotMinBytes = 1 }
        let target = fixture.path("target")
        _ = try engine.scanner.scan(path: target, forceFull: true)
        let before = try #require(try engine.cache.node(path: target)).totalBytes

        try fixture.write("target/b.bin", bytes: 3_000_000)
        _ = try engine.scanner.scan(path: target, forceFull: true)
        let after = try #require(try engine.cache.node(path: target)).totalBytes

        let context = try AIContextBuilder(engine: engine).build(path: target, inventory: nil)
        #expect(context.growth.points.count == 2)
        #expect(context.growth.previousBytes == before)
        #expect(context.growth.deltaSincePrevious == after - before)
        #expect(context.growth.previousSnapshotAt != nil)
        #expect(context.growth.firstSeenAt != nil)
    }
}

@Suite struct AIResponseParserTests {
    @Test func parsesPlainJSON() throws {
        let reply = try AIResponseParser.parse(#"{"verdict":"delete","summary":"可删","reasons":["旧版本"]}"#)
        #expect(reply.verdict == .delete)
        #expect(reply.summary == "可删")
        #expect(reply.category.isEmpty)
        #expect(reply.reasons == ["旧版本"])
    }

    @Test func parsesFencedJSONWithSurroundingText() throws {
        let raw = """
        我判断如下：
        ```json
        {"verdict": "keep", "summary": "正在使用", "category": "SDK"}
        ```
        以上。
        """
        let reply = try AIResponseParser.parse(raw)
        #expect(reply.verdict == .keep)
        #expect(reply.category == "SDK")
        #expect(reply.reasons.isEmpty)
    }

    @Test func handlesBracesAndEscapedQuotesInStrings() throws {
        let raw = #"说明 {"verdict":"review","summary":"里面有 } 和 \" 引号","reasons":["看 {a} 目录"]} 结束"#
        let reply = try AIResponseParser.parse(raw)
        #expect(reply.verdict == .review)
        #expect(reply.summary.contains("}"))
        #expect(reply.summary.contains("\""))
        #expect(reply.reasons == ["看 {a} 目录"])
    }

    @Test func acceptsChineseVerdictWithSpaces() throws {
        let reply = try AIResponseParser.parse(#"{"verdict":" 建议删除 ","summary":"x"}"#)
        #expect(reply.verdict == .delete)
    }

    @Test func rejectsUnknownVerdict() {
        #expect(throws: (any Error).self) {
            try AIResponseParser.parse(#"{"verdict":"maybe","summary":"x"}"#)
        }
    }

    @Test func rejectsTextWithoutJSON() {
        #expect(throws: (any Error).self) {
            try AIResponseParser.parse("我觉得可以删")
        }
    }
}

@Suite(.serialized) struct AIAnalysisServiceTests {
    private func makeEngine(_ fixture: Fixture) throws -> Engine {
        try fixture.write("target/blob.bin", bytes: 2_000_000)
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.path("target"))
        return engine
    }

    private func commandConfig(_ script: String, timeout: Int = 30) -> AIConfig {
        AIConfig(backend: .command, command: "/bin/sh", arguments: ["-c", script], timeoutSeconds: timeout)
    }

    @Test func commandBackendStoresResult() async throws {
        let fixture = try Fixture()
        let engine = try makeEngine(fixture)
        let json = #"{"verdict":"delete","summary":"可以删","category":"缓存","source":"下载","impact":"会重新下载","reasons":["r1","r2"]}"#
        try engine.updateConfig { $0.ai = self.commandConfig("cat > /dev/null; printf '%s' '\(json)'") }

        let service = engine.ai
        let target = fixture.path("target")
        let result = try await service.analyze(path: target, inventory: nil)
        #expect(result.path == target)
        #expect(result.reply.verdict == .delete)
        #expect(result.bytesAtAnalysis == (try #require(try engine.cache.node(path: target))).totalBytes)
        #expect(result.backend == "命令行：/bin/sh")
        #expect(service.store.result(for: target)?.reply.summary == "可以删")
        #expect(engine.ai.store.result(for: target) != nil)
    }

    @Test func commandFailureThrows() async throws {
        let fixture = try Fixture()
        let engine = try makeEngine(fixture)
        try engine.updateConfig { $0.ai = self.commandConfig("printf 'boom' >&2; exit 3") }
        await #expect(throws: (any Error).self) {
            _ = try await engine.ai.analyze(path: fixture.path("target"), inventory: nil)
        }
    }

    @Test func commandTimeoutThrows() async throws {
        let fixture = try Fixture()
        let engine = try makeEngine(fixture)
        try engine.updateConfig { $0.ai = self.commandConfig("sleep 5", timeout: 1) }
        await #expect(throws: (any Error).self) {
            _ = try await engine.ai.analyze(path: fixture.path("target"), inventory: nil)
        }
    }

    @Test func unknownPathThrows() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        #expect(throws: (any Error).self) {
            try engine.ai.prompt(for: fixture.path("not-scanned"), inventory: nil)
        }
    }
}

@Suite struct CleanupPlanMergeTests {
    private func item(_ path: String, id: String? = nil, risk: RuleRisk = .safe) -> PlanItem {
        PlanItem(id: id ?? "path:" + path, title: path, ruleID: nil, action: .removePath(path), estimatedBytes: 1, risk: risk, reason: "x", alwaysDelete: false)
    }

    @Test func mergesAndDropsDescendantPaths() {
        let command = CommandTarget(executable: "brew", arguments: ["cleanup"], measurePaths: [])
        let commandItem = PlanItem(id: "command:brew", title: "brew", ruleID: "brew", action: .command(command), estimatedBytes: 0, risk: .safe, reason: "执行", alwaysDelete: false)
        let first = CleanupPlan(title: "a", items: [item("/tmp/a/b"), item("/a", id: "keep"), commandItem])
        let second = CleanupPlan(title: "b", items: [item("/tmp/a"), item("/tmp/a/b"), commandItem])
        let merged = CleanupPlan.merged([first, second], title: "合并")
        #expect(merged.title == "合并")
        #expect(merged.items.filter { $0.id == "path:/tmp/a/b" }.isEmpty)
        #expect(merged.items.contains { $0.id == "path:/tmp/a" })
        #expect(merged.items.filter { $0.id == "command:brew" }.count == 1)
        #expect(merged.items.count == 3)
    }
}

@Suite struct AppConfigAITests {
    @Test func oldConfigWithoutAIUsesDefaults() throws {
        let json = #"{"scanRoots":["/tmp"],"deletionMode":"trash"}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.ai == AIConfig())
        #expect(config.ai.backend == .acp)
        #expect(config.ai.acpCommand == "dsh")
        #expect(config.ai.acpArguments == ["--profile", "acp"])
        #expect(config.ai.backendTitle == "常驻 dsh（DeepSeek-V4.1-Flash）")
    }

    @Test func partialAIConfigKeepsDefaults() throws {
        let json = #"{"ai":{"backend":"openAI","model":"m"}}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.ai.backend == .openAI)
        #expect(config.ai.model == "m")
        #expect(config.ai.baseURL == AIConfig().baseURL)
        #expect(config.ai.timeoutSeconds == 300)
        #expect(config.ai.backendTitle == "接口：m")
    }
}

@Suite struct AppConfigScanRootTests {
    @Test func oldHomeRootMigratesToDisk() throws {
        let json = #"{"scanRoots":["~"]}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.scanRoots == ["/"])
    }

    @Test func customRootsAreKept() throws {
        let json = #"{"scanRoots":["~/code"]}"#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        #expect(config.scanRoots == ["~/code"])
    }

    @Test func systemVolumesAreAlwaysSkipped() {
        var config = AppConfig()
        config.skipPaths = []
        config.privacySkipPaths = []
        #expect(config.effectiveSkipPaths().contains("/System/Volumes"))
    }
}

@Suite(.serialized) struct ACPClientTests {
    private static let script = #"""
    import json
    import os
    import sys

    counter = sys.argv[1] if len(sys.argv) > 1 else None
    if counter:
        with open(counter, "a") as handle:
            handle.write(str(os.getpid()) + "\n")
            handle.flush()

    sessions = 0
    next_permission = 1000
    pending = {}


    def send(message):
        sys.stdout.write(json.dumps(message, separators=(",", ":")) + "\n")
        sys.stdout.flush()


    def answer(session_id, request_id, cancelled):
        if cancelled:
            text = '{"verdict":"delete","summary":"可以删","category":"缓存","source":"下载","impact":"会重新下载","reasons":["r1","r2"]}'
        else:
            text = '{"verdict":"oops"}'
        middle = len(text) // 2
        for part in (text[:middle], text[middle:]):
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "sessionId": session_id,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": part}},
            }})
        send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})


    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        message = json.loads(line)
        method = message.get("method")

        if method == "initialize":
            send({"jsonrpc": "2.0", "id": message["id"], "result": {
                "protocolVersion": 1,
                "agentInfo": {"name": "fake-dsh"},
                "agentCapabilities": {"sessionCapabilities": {"close": {}}},
            }})
        elif method == "session/new":
            sessions += 1
            send({"jsonrpc": "2.0", "id": message["id"], "result": {
                "sessionId": "s%d" % sessions,
                "configOptions": [{"id": "model", "name": "Model", "currentValue": "default"}],
            }})
        elif method == "session/set_config_option":
            send({"jsonrpc": "2.0", "id": message["id"], "result": {}})
        elif method == "session/close":
            send({"jsonrpc": "2.0", "id": message["id"], "result": {}})
        elif method == "session/prompt":
            prompt = message["params"]["prompt"][0]["text"]
            session_id = message["params"]["sessionId"]
            if "target-exit" in prompt:
                sys.exit(1)
            if "target-hang" in prompt:
                continue
            permission_id = next_permission
            next_permission += 1
            pending[permission_id] = (message["id"], session_id)
            send({"jsonrpc": "2.0", "id": permission_id, "method": "session/request_permission", "params": {
                "sessionId": session_id,
                "toolCall": {"toolCallId": "call-1", "title": "read file"},
                "options": [],
            }})
        elif "id" in message and message["id"] in pending:
            request_id, session_id = pending.pop(message["id"])
            outcome = message.get("result", {}).get("outcome", {}).get("outcome")
            answer(session_id, request_id, outcome == "cancelled")
    """#

    private func makeEngine(_ fixture: Fixture, targets: [String]) throws -> Engine {
        for target in targets {
            try fixture.write("\(target)/blob.bin", bytes: 2_000_000)
        }
        let engine = try fixture.engine()
        _ = try engine.scanner.scan(path: fixture.root)
        return engine
    }

    private func acpConfig(_ fixture: Fixture, timeout: Int = 30) throws -> AIConfig {
        let scriptPath = fixture.path("fake-acp.py")
        try fixture.write("fake-acp.py", bytes: 0, content: Self.script)
        let counter = fixture.path("acp-starts.txt")
        return AIConfig(
            backend: .acp,
            acpCommand: "/usr/bin/python3",
            acpArguments: ["-I", scriptPath, counter],
            acpModel: "",
            timeoutSeconds: timeout
        )
    }

    private func startCount(_ fixture: Fixture) throws -> Int {
        let path = fixture.path("acp-starts.txt")
        guard FileManager.default.fileExists(atPath: path) else { return 0 }
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return text.split(separator: "\n").count
    }

    @Test func twoAnalysesReuseOneProcess() async throws {
        let fixture = try Fixture()
        let engine = try makeEngine(fixture, targets: ["one", "two"])
        let config = try acpConfig(fixture)
        try engine.updateConfig { $0.ai = config }
        defer { engine.shutdownAI() }

        let first = try await engine.ai.analyze(path: fixture.path("one"), inventory: nil)
        let second = try await engine.ai.analyze(path: fixture.path("two"), inventory: nil)
        #expect(first.reply.verdict == .delete)
        #expect(second.reply.verdict == .delete)
        #expect(try startCount(fixture) == 1)
    }

    @Test func concurrentAnalysesShareOneProcess() async throws {
        let fixture = try Fixture()
        let engine = try makeEngine(fixture, targets: ["one", "two"])
        let config = try acpConfig(fixture)
        try engine.updateConfig { $0.ai = config }
        defer { engine.shutdownAI() }

        async let first = engine.ai.analyze(path: fixture.path("one"), inventory: nil)
        async let second = engine.ai.analyze(path: fixture.path("two"), inventory: nil)
        let results = try await [first, second]
        #expect(results.allSatisfy { $0.reply.verdict == .delete })
        #expect(try startCount(fixture) == 1)
    }

    @Test func crashedProcessRestartsOnNextAsk() async throws {
        let fixture = try Fixture()
        let engine = try makeEngine(fixture, targets: ["target-exit", "target-ok"])
        let config = try acpConfig(fixture)
        try engine.updateConfig { $0.ai = config }
        defer { engine.shutdownAI() }

        var failed = false
        do {
            _ = try await engine.ai.analyze(path: fixture.path("target-exit"), inventory: nil)
        } catch {
            failed = true
        }
        #expect(failed)
        #expect(try startCount(fixture) == 1)

        let result = try await engine.ai.analyze(path: fixture.path("target-ok"), inventory: nil)
        #expect(result.reply.verdict == .delete)
        #expect(try startCount(fixture) == 2)
    }

    @Test func promptTimeoutThrows() async throws {
        let fixture = try Fixture()
        let engine = try makeEngine(fixture, targets: ["target-hang"])
        let config = try acpConfig(fixture, timeout: 1)
        try engine.updateConfig { $0.ai = config }
        defer { engine.shutdownAI() }

        var message = ""
        do {
            _ = try await engine.ai.analyze(path: fixture.path("target-hang"), inventory: nil)
        } catch {
            message = error.localizedDescription
        }
        #expect(message.contains("超时"), "\(message)")
    }
}

@Suite struct CheckedPlanTests {
    private func candidate(_ path: String) -> RuleCandidate {
        RuleCandidate(
            path: path, name: PathUtil.lastComponent(path), bytes: 1_000, lastUsed: 0, family: nil, version: nil,
            decision: .remove, reasons: ["测试"], referencedBy: [], sizeFromCache: true
        )
    }

    private func rule(_ id: String, _ target: RuleTarget) -> CleanupRule {
        CleanupRule(id: id, title: id, ecosystem: "测试", category: .custom, risk: .safe, summary: "", recovery: "", target: target)
    }

    /// 命令规则的测量路径和路径规则的候选重合时，两者的勾选互不影响。
    @Test func commandRulesAreCheckedIndependently() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        let shared = "/tmp/msm-shared-store"
        let pathRule = RuleEvaluation(rule: rule("paths", .paths([shared])), candidates: [candidate(shared)], note: nil)
        let commandRule = RuleEvaluation(
            rule: rule("command", .command(CommandTarget(executable: "true", arguments: [], measurePaths: [shared]))),
            candidates: [candidate(shared)], note: nil
        )
        let evaluations = [pathRule, commandRule]

        // 只勾路径：不能带上命令。
        let onlyPath = engine.rules.plan(from: evaluations, checkedPaths: [shared], checkedCommandRules: [])
        #expect(onlyPath.items.map(\.id) == ["path:" + shared])

        // 只勾命令：不能带上路径。
        let onlyCommand = engine.rules.plan(from: evaluations, checkedPaths: [], checkedCommandRules: ["command"])
        #expect(onlyCommand.items.map(\.id) == ["command:command"])

        let both = engine.rules.plan(from: evaluations, checkedPaths: [shared], checkedCommandRules: ["command"])
        #expect(Set(both.items.map(\.id)) == ["path:" + shared, "command:command"])
    }
}
