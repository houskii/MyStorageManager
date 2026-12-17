import Foundation
@testable import MSMCore
import Testing

struct AICleanupTests {
    private struct Request: Decodable {
        struct Row: Decodable {
            let id: String
            let type: String
            let ext: String?
            let ageDays: Double
        }
        let instruction: String
        let candidates: [Row]
    }

    private func groups(_ prompt: String) throws -> [Request] {
        let data = try #require(prompt.split(separator: "\n").last)
        return try JSONDecoder().decode([Request].self, from: Data(data.utf8))
    }

    private func select(_ ids: [String]) throws -> String {
        String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
    }

    private func all(_ prompt: String) throws -> String {
        try select(groups(prompt).flatMap(\.candidates).map(\.id))
    }

    private func item(_ action: PlanAction, rule: String? = nil, forced: Bool = false) -> PlanItem {
        PlanItem(id: "local:" + action.primaryPath, title: "private-title", ruleID: rule, action: action,
                 estimatedBytes: 999999, risk: .review, reason: "private-reason", alwaysDelete: forced)
    }

    private func rule(_ path: String) -> CleanupRule {
        var rule = CleanupRule(id: "private-id", title: "private-tag", ecosystem: "test", category: .custom,
                               risk: .review, summary: "private-summary", recovery: "private-recovery",
                               target: .paths([path]), isCustom: true)
        rule.cleanupInstruction = "只清理 7 天前的 .log 文件"
        rule.cleanupMode = .trash
        return rule
    }

    @Test func cleanupRuleCodingIsBackwardCompatible() throws {
        let original = rule("/fixture")
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let roundTrip = try decoder.decode(CleanupRule.self, from: encoder.encode(original))
        #expect(roundTrip == original)
        var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(original)) as? [String: Any])
        object.removeValue(forKey: "cleanupInstruction")
        object.removeValue(forKey: "cleanupMode")
        let legacy = try decoder.decode(CleanupRule.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.cleanupInstruction == nil)
        #expect(legacy.cleanupMode == nil)
        #expect(legacy.title == original.title)
    }

    @Test func customDirectoryOffersOnlySafeImmediateChildren() async throws {
        let f = try Fixture()
        let root = f.path("private-dir")
        let old = try f.write("private-dir/private-old.log", bytes: 8192, content: "private-contents")
        let recent = try f.write("private-dir/private-new.log", bytes: 100)
        let other = try f.write("private-dir/private-old.txt", bytes: 50)
        let locked = try f.write("private-dir/locked.log", bytes: 100)
        let nested = try f.write("private-dir/subfolder/nested.log", bytes: 100)
        _ = try f.write("private-dir/repo/.git/config", bytes: 1)
        let outside = try f.write("outside.log", bytes: 10)
        try FileManager.default.createSymbolicLink(atPath: root + "/link.log", withDestinationPath: outside)
        for path in [old, other, locked, nested] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -9 * 86400)],
                                                  ofItemAtPath: path)
        }
        let custom = rule(root)
        var config = AppConfig()
        config.ai.apiKey = "private-key"
        config.customRules = [custom]
        config.protectedPaths = [locked]
        config.deletionMode = .delete
        let original = item(.removePath(root), rule: custom.id)
        let plan = CleanupPlan(title: "private-plan", items: [original])
        let result = try await AICleanup.plan(plan, config: config) { prompt in
            #expect(!prompt.contains(f.root))
            #expect(!prompt.contains("private-"))
            #expect(!prompt.contains("nested"))
            let request = try #require(try groups(prompt).first)
            #expect(request.instruction == custom.cleanupInstruction)
            #expect(request.candidates.count == 4)
            let matches = request.candidates.filter { $0.type == "file" && $0.ext == "log" && $0.ageDays > 7 }
            #expect(matches.count == 1)
            return try select(matches.map(\.id))
        }
        let chosen = try #require(result.items.first)
        #expect(result.items.count == 1)
        #expect(chosen.action == .removeChildren(parent: root, children: [old]))
        #expect(chosen.id == original.id)
        #expect(chosen.ruleID == custom.id)
        #expect(chosen.estimatedBytes == FileStat.lstat(old)?.allocatedBytes)
        #expect(chosen.deletionMode == .trash)
        #expect(chosen.aiFingerprint?.count == 1)
        #expect(chosen.aiFingerprint?[old] != nil)
        #expect(AICleanup.isUnchanged(result))
        try f.append("private-dir/private-new.log", bytes: 1)
        #expect(AICleanup.isUnchanged(result))
        try f.append("private-dir/private-old.log", bytes: 1)
        #expect(!AICleanup.isUnchanged(result))
        #expect([old, recent, other, locked, nested, outside].allSatisfy(FileStat.exists))
    }

    @Test func builtinsOnlyNarrowProvidedPathsAndApplyOverrides() async throws {
        let f = try Fixture()
        let first = try f.write("cache/first.tmp", bytes: 10)
        let second = try f.write("cache/second.tmp", bytes: 10)
        _ = try f.write("cache/unselected.tmp", bytes: 10)
        let whole = try f.write("whole/inner", bytes: 10)
        var config = AppConfig()
        config.ruleOverrides["ai.codex-tmp"] = RuleOverride(enabled: true, olderThanDays: 12)
        config.ruleOverrides["gradle.build-cache"] = RuleOverride(enabled: true)
        let group = item(.removeChildren(parent: f.path("cache"), children: [first, second]), rule: "ai.codex-tmp")
        let directory = item(.removePath(PathUtil.parent(whole)), rule: "gradle.build-cache")
        let plan = CleanupPlan(title: "test", items: [group, directory])
        let result = try await AICleanup.plan(plan, config: config) { prompt in
            let sent = try groups(prompt)
            #expect(sent.count == 2)
            #expect(sent.first?.instruction.contains("12 天") == true)
            #expect(sent.first?.instruction.contains(".tmp") == true)
            #expect(sent.last?.instruction.contains("任务输出缓存") == true)
            #expect(!prompt.contains(".gradle"))
            #expect(!prompt.contains(f.root))
            #expect(sent.map { $0.candidates.count } == [2, 1])
            let ids = sent.compactMap { $0.candidates.last?.id }
            return try select(ids.reversed())
        }
        #expect(result.items.map(\.action) == [
            .removeChildren(parent: f.path("cache"), children: [second]), directory.action
        ])
        #expect(result.items.map(\.ruleID) == [group.ruleID, directory.ruleID])
        #expect(result.items.first?.estimatedBytes == FileStat.lstat(second)?.allocatedBytes)
        #expect(AICleanup.isUnchanged(result))
    }

    @Test func customFolderPassesRuleEnginePreflightWithoutReopeningTheGroup() async throws {
        let f = try Fixture()
        let first = try f.write("logs/a.log", bytes: 16)
        let second = try f.write("logs/b.log", bytes: 16)
        let protected = try f.write("logs/c.log", bytes: 16)
        let engine = try f.engine()
        var custom = rule(f.path("logs"))
        custom.cleanupInstruction = "只清理 .log 文件"
        try engine.updateConfig {
            $0.customRules = [custom]
            $0.protectedPaths = [protected]
        }
        let evaluation = engine.rules.evaluate(custom)
        let folder = try #require(engine.rules.folders(from: [evaluation]).first)
        let plan = engine.rules.plan(folders: [(folder, true)], title: "test")
        let selected = try await AICleanup.plan(plan, config: engine.config) { prompt in
            let rows = try groups(prompt).flatMap(\.candidates)
            #expect(rows.count == 2)
            return try select(rows.prefix(1).map(\.id))
        }
        #expect(selected.items.first?.action == .removeChildren(parent: f.path("logs"), children: [first]))
        #expect(engine.rules.isCurrent(selected))
        let narrowed = try await AICleanup.plan(selected, config: engine.config) { prompt in
            let rows = try groups(prompt).flatMap(\.candidates)
            #expect(rows.count == 1)
            return try select(rows.map(\.id))
        }
        #expect(narrowed.items == selected.items)
        #expect(AICleanup.isUnchanged(narrowed))
        #expect([first, second, protected].allSatisfy(FileStat.exists))
        try engine.updateConfig { $0.customRules[0].enabled = false }
        #expect(!engine.rules.isCurrent(narrowed))
    }

    @Test func overridesAndForcedDeletionRemainLocal() async throws {
        let f = try Fixture()
        let a = try f.write("a", bytes: 1)
        let b = try f.write("b", bytes: 1)
        let c = try f.write("c", bytes: 1)
        let d = try f.write("d", bytes: 1)
        var custom = rule(a)
        custom.cleanupInstruction = nil
        custom.cleanupMode = .delete
        var config = AppConfig()
        config.customRules = [custom]
        config.ruleOverrides["system.trash"] = RuleOverride(enabled: true)
        let plan = CleanupPlan(title: "", items: [
            item(.removePath(a), rule: custom.id), item(.removePath(b)), item(.removePath(c), forced: true),
            item(.removePath(d), rule: "system.trash")
        ])
        let result = try await AICleanup.plan(plan, config: config) { try all($0) }
        #expect(result.items.map(\.deletionMode) == [.delete, .trash, .delete, .delete])
        #expect(result.items.map(\.alwaysDelete) == [false, false, true, true])
    }

    @Test func excludedActionsDoNotCallModel() async throws {
        let f = try Fixture()
        let file = try f.write("protected/example", bytes: 1)
        let other = try f.write("ignored", bytes: 1)
        var config = AppConfig()
        config.protectedPaths = [file]
        let plan = CleanupPlan(title: "", items: [
            item(.removePath(file)), item(.removePath(PathUtil.parent(file))),
            item(.removePath(other), rule: "unknown"),
            item(.removePath(other), rule: "gradle.build-cache"),
            item(.git(.pruneWorktrees(commonDir: f.root))),
            item(.command(CommandTarget(executable: "ignored", arguments: [], measurePaths: [])))
        ])
        let result = try await AICleanup.plan(plan, config: config) { _ in
            Issue.record("Excluded actions reached the model")
            return "[]"
        }
        #expect(result.items.isEmpty)
    }

    @Test func finderLockExcludesFileAndInvalidatesPreview() async throws {
        let f = try Fixture()
        let path = try f.write("locked.log", bytes: 8)
        let plan = CleanupPlan(title: "", items: [item(.removePath(path))])
        let preview = try await AICleanup.plan(plan, config: AppConfig()) { try all($0) }
        #expect(AICleanup.isUnchanged(preview))
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: path) }
        #expect(!AICleanup.isUnchanged(preview))
        let locked = try await AICleanup.plan(plan, config: AppConfig()) { _ in
            Issue.record("Immutable file reached model")
            return "[]"
        }
        #expect(locked.items.isEmpty)
    }

    @Test func invalidRepliesFailTheEntirePlan() async throws {
        let f = try Fixture()
        let file = try f.write("secret.log", bytes: 1)
        let plan = CleanupPlan(title: "", items: [item(.removePath(file))])
        let empty = try await AICleanup.plan(plan, config: AppConfig()) { _ in "[]" }
        #expect(empty.items.isEmpty)
        for reply in ["", "{}", "null", "[42]", "[\"unknown\"]", "text []", "[] []", "[]\nexplanation",
                      "[\"ID\",\"ID\"]", "[\"ID\",]", "[\"ID\",\"unknown\"]", "[\"\(file)\"]",
                      "{\"ids\":[\"ID\"],\"mode\":\"delete\"}"] {
            await #expect(throws: MSMError.self) {
                try await AICleanup.plan(plan, config: AppConfig()) { prompt in
                    let id = try #require(try groups(prompt).first?.candidates.first?.id)
                    return reply.replacingOccurrences(of: "ID", with: id)
                }
            }
        }
        do {
            _ = try await AICleanup.plan(plan, config: AppConfig()) { _ in throw MSMError(file) }
            Issue.record("Expected transport failure")
        } catch let error as MSMError {
            #expect(!error.message.contains(file))
        }
    }

    @Test func staleOrTamperedSelectionsFailClosed() async throws {
        let f = try Fixture()
        let file = try f.write("a.log", bytes: 8)
        let other = try f.write("b.log", bytes: 8)
        let plan = CleanupPlan(title: "", items: [item(.removePath(file))])
        #expect(!AICleanup.isUnchanged(plan))
        let result = try await AICleanup.plan(plan, config: AppConfig()) { try all($0) }
        var copy = try JSONDecoder().decode(CleanupPlan.self, from: JSONEncoder().encode(result))
        #expect(AICleanup.isUnchanged(copy))
        copy.items[0].action = .removePath(other)
        #expect(!AICleanup.isUnchanged(copy))
        try FileManager.default.moveItem(atPath: file, toPath: f.path("moved"))
        #expect(!AICleanup.isUnchanged(result))
        try f.write("a.log", bytes: 8)
        #expect(!AICleanup.isUnchanged(result))
        do {
            _ = try await AICleanup.plan(plan, config: AppConfig()) { prompt in
                try f.append("a.log", bytes: 1)
                return try all(prompt)
            }
            Issue.record("File changed during inference")
        } catch let error as MSMError {
            #expect(error.message.contains("变化"))
        }
    }

    @Test func invalidScopeAndSensitiveInstructionsAreRejected() async throws {
        let f = try Fixture()
        let file = try f.write("folder/a.log", bytes: 10)
        let outside = try f.write("other.log", bytes: 10)
        let parent = PathUtil.parent(file)
        let invalid = item(.removeChildren(parent: parent, children: [outside]))
        for items in [[invalid], [item(.removePath(parent)), item(.removePath(file))]] {
            await #expect(throws: MSMError.self) {
                try await AICleanup.plan(CleanupPlan(title: "", items: items), config: AppConfig()) { _ in
                    Issue.record("Invalid scope reached model")
                    return "[]"
                }
            }
        }
        for instruction in ["   ", "delete \(file)", "API_KEY=fixture", String(repeating: "旧", count: 1025)] {
            var custom = rule(parent)
            custom.cleanupInstruction = instruction
            var config = AppConfig()
            config.customRules = [custom]
            let plan = CleanupPlan(title: "", items: [item(.removePath(parent), rule: custom.id)])
            await #expect(throws: MSMError.self) {
                try await AICleanup.plan(plan, config: config) { _ in
                    Issue.record("Sensitive instruction reached model")
                    return "[]"
                }
            }
        }
    }

    @Test func evenAnEmptyCustomDirectoryCannotBecomeAWholeDeletion() async throws {
        let f = try Fixture()
        let root = f.path("empty")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: false)
        let custom = rule(root)
        var config = AppConfig()
        config.customRules = [custom]
        let selected = item(.removePath(root), rule: custom.id)
        let empty = try await AICleanup.plan(CleanupPlan(title: "", items: [selected]), config: config) { _ in
            Issue.record("Empty directory reached model")
            return "[]"
        }
        #expect(empty.items.isEmpty)
        let mixed = CleanupPlan(title: "", items: [selected, item(.removePath(root))])
        await #expect(throws: MSMError.self) {
            try await AICleanup.plan(mixed, config: config) { _ in
                Issue.record("Overlapping whole selection reached model")
                return "[]"
            }
        }
    }

    @Test func candidateLimitIsAtomic() async throws {
        let f = try Fixture()
        let root = f.path("logs")
        let custom = rule(root)
        var config = AppConfig()
        config.customRules = [custom]
        let plan = CleanupPlan(title: "", items: [item(.removePath(root), rule: custom.id)])
        for index in 1...200 { try f.write("logs/\(index).log", bytes: 1) }
        let result = try await AICleanup.plan(plan, config: config) { try all($0) }
        #expect(result.items.first?.aiFingerprint?.count == 200)
        try f.write("logs/201.log", bytes: 1)
        do {
            _ = try await AICleanup.plan(plan, config: config) { _ in
                Issue.record("Oversized plan was split or truncated")
                return "[]"
            }
            Issue.record("Expected 200-candidate limit")
        } catch let error as MSMError {
            #expect(error.message.contains("200"))
        }
    }
}
