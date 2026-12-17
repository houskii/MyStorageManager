import Foundation
@testable import MSMCore
import Testing

@Suite(.serialized) struct DeveloperProfileTests {
    @Test func fileIndexIsOptInAndPersists() throws {
        var config = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        #expect(config.fullIndexPaths.isEmpty)
        config.fullIndexPaths = ["~/example"]
        let restored = try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(config))
        #expect(restored.fullIndexPaths == ["~/example"])
        #expect(restored.enabledRuleCount == 0)
    }

    @Test func emptyAndLegacyConfigRequireExplicitConsent() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        #expect(engine.config.developerProfiles.isEmpty)
        #expect(engine.config.enabledRuleCount == 0)
        #expect(BuiltinRules.all.allSatisfy { !$0.enabled })
        #expect(engine.rules.evaluateAll().isEmpty)
        #expect(engine.rules.ruleTargets().isEmpty)
        let json = #"""
        {"ruleOverrides":{"gradle.caches-versions":{"keepLatest":5},"python.pip-cache":{"enabled":true},
        "node.npm-cache":{"enabled":false}},"customRules":[{"id":"mine","title":"test",
        "target":{"kind":"paths","paths":["~/test"]}}]}
        """#
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8))
        try engine.updateConfig { $0 = config }
        #expect(config.enabledRuleCount == 2)
        #expect(engine.rules.effectiveRules().filter(\.enabled).map(\.id) == ["python.pip-cache", "mine"])
        try engine.updateConfig { $0.applyProfiles([.ai], changes: [:], cache: engine.cache, home: fixture.root) }
        let loaded = AppConfig.load(from: engine.paths)
        #expect(loaded.developerProfiles == [.ai])
        #expect(loaded.ruleOverrides == config.ruleOverrides)
        #expect(loaded.customRules == config.customRules)
        #expect(loaded.enabledRuleCount == 2)
    }

    @Test func onlyExistingScannedUnprotectedPathsCanBeAdded() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        let pip = "python.pip-cache"
        let folder = "Library/Caches/pip"
        try fixture.write(folder + "/wheel", bytes: 3000)
        var config = AppConfig()
        config.patrol.watch = fixture.path(folder)
        #expect(config.enabledRuleCount == 0)
        let changes = [pip: true]
        #expect(config.applyProfiles([.python], changes: changes, cache: engine.cache, home: fixture.root) == [pip])
        _ = try engine.scanner.scan(path: fixture.path("Library"))
        config.protectedPaths = [fixture.path(folder)]
        #expect(config.applyProfiles([.python], changes: changes, cache: engine.cache, home: fixture.root) == [pip])
        config.protectedPaths = []
        #expect(config.applyProfiles([.node], changes: changes, cache: engine.cache, home: fixture.root) == [pip])
        #expect(config.enabledRuleCount == 0)
        config.applyProfiles([.python, .ai], changes: [:], cache: engine.cache, home: fixture.root)
        #expect(config.enabledRuleCount == 0)
        #expect(config.applyProfiles([.python], changes: changes, cache: engine.cache, home: fixture.root).isEmpty)
        #expect(config.enabledRuleCount == 1)
        #expect(config.patrol.watch == fixture.path(folder))
        try FileManager.default.moveItem(atPath: fixture.path(folder), toPath: fixture.path("moved"))
        config.applyProfiles([], changes: [pip: false], cache: engine.cache, home: fixture.root)
        #expect(config.enabledRuleCount == 0)
        #expect(config.applyProfiles([.python], changes: changes, cache: engine.cache, home: fixture.root) == [pip])
        try FileManager.default.createSymbolicLink(atPath: fixture.path(folder), withDestinationPath: fixture.path("moved"))
        #expect(config.applyProfiles([.python], changes: changes, cache: engine.cache, home: fixture.root) == [pip])
    }

    @Test func disablingARuleInvalidatesAnOpenPreview() throws {
        let fixture = try Fixture()
        try fixture.write("cache/data", bytes: 1024)
        let engine = try fixture.engine()
        let rule = CleanupRule(id: "user.cache", title: "cache", ecosystem: "test", category: .custom,
                               risk: .review, summary: "", recovery: "", target: .paths([fixture.path("cache")]))
        try engine.updateConfig { $0.customRules = [rule] }
        let folders = engine.rules.folders(from: engine.rules.evaluateAll())
        let folder = try #require(folders.first)
        var selection = CleanupSelection()
        selection.setChecked(true, folder: folder)
        let plan = engine.rules.plan(folders: selection.selected(from: folders), title: "test")
        #expect(plan.items.count == 1)
        #expect(engine.rules.isCurrent(plan))
        try engine.updateConfig { $0.ruleOverrides[rule.id] = RuleOverride(enabled: false) }
        #expect(!engine.rules.isCurrent(plan))
    }

    @Test func newPreviewIsEmptyEvenWithEnabledCandidates() {
        let safe = CleanupFolder(path: "/tmp/safe", ruleID: "test", ruleTitle: "safe", risk: .safe,
                                 wholeBytes: 20, partialPaths: ["/tmp/safe/test"], partialBytes: 10, allowWhole: true, note: nil)
        let review = CleanupFolder(path: "/tmp/cache", ruleID: "ai.claude-cache", ruleTitle: "review", risk: .review,
                                   wholeBytes: 20, partialPaths: ["/tmp/cache/test.cache"], partialBytes: 10, allowWhole: false, note: nil)
        let folders = [safe, review]
        var selection = CleanupSelection()
        #expect(selection.selected(from: folders).isEmpty)
        selection.setChecked(true, folder: safe)
        selection.setWhole(true, folder: safe)
        #expect(selection.selected(from: folders).count == 1)
        #expect(selection.useWhole(safe))
        selection.setChecked(false, folder: safe)
        #expect(!selection.useWhole(safe))
        selection.setChecked(true, folder: review)
        selection.setWhole(true, folder: review)
        #expect(!selection.useWhole(review))
        #expect(CleanupSelection().selected(from: folders).isEmpty)
    }

    @Test func suggestionsHaveSingleConcreteTargets() {
        let rules = DeveloperProfile.allCases.flatMap(\.rules)
        #expect(Set(rules.map(\.id)).count == rules.count)
        #expect(rules.allSatisfy { $0.profilePath != nil && !$0.enabled && !$0.alwaysDelete })
        #expect(DeveloperProfile.ai.rules.compactMap(\.profilePath) == ["~/.codex/tmp", "~/.claude/cache"])
    }

    @Test func aiRulesAllowOnlyIdleExpiredCacheFiles() throws {
        let fixture = try Fixture()
        let engine = try fixture.engine()
        for var rule in DeveloperProfile.ai.rules {
            guard case .aged(var target) = rule.target else { Issue.record("必须按时间筛选"); continue }
            let ext = rule.id == "ai.codex-tmp" ? ".tmp" : ".cache"
            let dir = rule.id + "/"
            for name in ["idle" + ext, "open" + ext, "auth" + ext, "session" + ext, "config.json",
                         "memory" + ext, "locked" + ext, "locked" + ext + ".lock", "sub" + ext + "/nested" + ext] {
                let path = try fixture.write(dir + name, bytes: 100)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -40 * 86400)], ofItemAtPath: path)
            }
            try fixture.write(dir + "recent" + ext, bytes: 100)
            let idle = fixture.path(dir + "idle" + ext)
            try FileManager.default.createSymbolicLink(atPath: fixture.path(dir + "link" + ext), withDestinationPath: idle)
            let open = try FileHandle(forReadingFrom: URL(fileURLWithPath: fixture.path(dir + "open" + ext)))
            defer { try? open.close() }
            target.parents = [fixture.path(rule.id)]
            rule.target = .aged(target)
            let disabled = engine.rules.evaluate(rule)
            #expect(engine.rules.plan(from: [disabled]).items.isEmpty)
            #expect(engine.rules.folders(from: [disabled]).isEmpty)
            rule.enabled = true
            let evaluation = engine.rules.evaluate(rule)
            #expect(evaluation.removable.map(\.path) == [idle])
            let folder = try #require(engine.rules.folders(from: [evaluation]).first)
            #expect(!folder.allowWhole)
            let action = engine.rules.plan(folders: [(folder, true)], title: "test").items.first?.action
            #expect(action == .removeChildren(parent: fixture.path(rule.id), children: [idle]))
        }
    }
}
