import Foundation
@testable import MSMCore
import Testing

@Suite struct VersionOrderTests {
    @Test func eapBuildsSortByNumber() {
        #expect(VersionOrder.isNewer("2.1.21-eap-10108", than: "2.1.21-eap-10035"))
        #expect(VersionOrder.isNewer("2.1.21-eap-10035", than: "2.0.255-bytekmp.beta.6"))
    }

    @Test func releaseBeatsPrerelease() {
        #expect(VersionOrder.isNewer("2.1.21", than: "2.1.21-eap-10108"))
        #expect(VersionOrder.isNewer("9.0", than: "9.0-milestone-1"))
    }

    @Test func numericComponentsCompareNumerically() {
        #expect(VersionOrder.isNewer("8.14.2", than: "8.9"))
        #expect(VersionOrder.isNewer("10.0", than: "9.4.1"))
        #expect(VersionOrder.compare("8.2", "8.2.0") == .orderedSame)
    }
}

@Suite struct ChangePercentTests {
    @Test func signAndPrecision() {
        #expect(Format.changePercent(172_000_000, from: 29_700_000_000) == "+0.6%")
        #expect(Format.changePercent(-28_500_000_000, from: 184_100_000_000) == "−15%")
        #expect(Format.changePercent(3_400_000_000, from: 1_000_000_000) == "+340%")
        #expect(Format.changePercent(1_000, from: 100_000_000_000) == "<0.1%")
    }

    @Test func newItemsCountAsFullIncrease() {
        #expect(Format.changePercent(261_000_000, from: nil) == "+100%")
        #expect(Format.changePercent(5, from: 0) == "+100%")
        #expect(Format.changePercent(-5, from: 0) == nil)
        #expect(Format.changePercent(0, from: 100) == nil)
    }
}

@Suite struct GitURLTests {
    @Test func scpStyle() {
        #expect(GitURL.normalize("git@code.example.com:ugc-android/App.git") == "code.example.com/ugc-android/App")
    }

    @Test func sshWithPort() {
        #expect(GitURL.normalize("ssh://git@Code.Example.com:29418/group/repo") == "code.example.com/group/repo")
    }

    @Test func httpsAndTrailingSlash() {
        #expect(GitURL.normalize("https://github.com/apple/swift.git/") == "github.com/apple/swift")
        #expect(GitURL.normalize("https://user@github.com/apple/swift") == "github.com/apple/swift")
    }

    @Test func sameRepoDifferentProtocolsGroupTogether() {
        #expect(GitURL.normalize("git@github.com:apple/swift.git") == GitURL.normalize("https://github.com/apple/swift"))
    }
}

@Suite struct ReferenceIndexTests {
    @Test func boundariesPreventPrefixMatches() {
        let text = "kotlin.native.version=2.1.21-eap-10035\ndistributionUrl=https\\://x/gradle-8.14.2-bin.zip"
        #expect(ReferenceIndex.contains(text, token: "2.1.21-eap-10035"))
        #expect(!ReferenceIndex.contains(text, token: "2.1.21-eap-1003"))
        #expect(ReferenceIndex.contains(text, token: "gradle-8.14.2-bin"))
        #expect(ReferenceIndex.contains(text, token: "8.14.2"))
        #expect(!ReferenceIndex.contains(text, token: "8.14"))
        #expect(!ReferenceIndex.contains(text, token: "4.2"))
    }
}

@Suite struct PathUtilTests {
    @Test func normalize() {
        #expect(PathUtil.normalize("~/a/./b/../c/") == PathUtil.home + "/a/c")
        #expect(PathUtil.normalize("/System/Volumes/Data/Users/x") == "/Users/x")
        #expect(PathUtil.normalize("/private/tmp/x") == "/private/tmp/x")
    }

    @Test func ancestry() {
        #expect(PathUtil.isAncestor("/a/b", of: "/a/b/c"))
        #expect(!PathUtil.isAncestor("/a/b", of: "/a/bc"))
        #expect(!PathUtil.isAncestor("/a/b", of: "/a/b"))
        #expect(PathUtil.isAncestor("/", of: "/a"))
        #expect(!PathUtil.isAncestor("/", of: "/"))
        #expect(PathUtil.components(of: "/a/b/c/d", under: "/a/b") == ["c", "d"])
        #expect(PathUtil.components(of: "/x", under: "/a") == nil)
        #expect(PathUtil.parent("/") == "/")
        #expect(PathUtil.parent("/a") == "/")
        #expect(PathUtil.parent("/a/b") == "/a")
        #expect(PathUtil.parent("/a/b/") == "/a")
        #expect(PathUtil.parent("") == "")
        #expect(PathUtil.lastComponent("/") == "/")
        #expect(PathUtil.lastComponent("/a") == "a")
        #expect(PathUtil.lastComponent("/a/b/") == "b")
        #expect(PathUtil.lastComponent("") == "")
    }
}

@Suite struct AttributionTests {
    private func entries(_ values: [String: Int64]) -> [String: SnapshotEntry] {
        Dictionary(uniqueKeysWithValues: values.map { ($0.key, SnapshotEntry(path: $0.key, depth: $0.key.split(separator: "/").count, bytes: $0.value, files: 0)) })
    }

    /// 扫描根是 / 时，"/" 的父目录还是 "/"：曾经因此无限递归，App 一启动就栈溢出崩溃。
    @Test func rootSlashDoesNotRecurseIntoItself() {
        let before = entries(["/": 10_000, "/Users": 6_000, "/Users/me": 6_000, "/private": 4_000])
        let after = entries(["/": 16_000, "/Users": 11_000, "/Users/me": 11_000, "/private": 5_000])
        let findings = Attribution(before: before, after: after, threshold: 1_000).findings(root: "/", sign: 1)
        #expect(findings.first?.path == "/Users/me")
        #expect(findings.first?.delta == 5_000)
    }

    @Test func drillsIntoDominantChild() {
        let before = entries(["/r": 10_000, "/r/a": 6_000, "/r/a/x": 3_000, "/r/a/y": 3_000, "/r/b": 4_000])
        let after = entries(["/r": 15_000, "/r/a": 11_000, "/r/a/x": 7_500, "/r/a/y": 3_500, "/r/b": 4_000])
        let findings = Attribution(before: before, after: after, threshold: 1_000).findings(root: "/r", sign: 1)
        #expect(findings.first?.path == "/r/a/x")
        #expect(findings.first?.delta == 4_500)
    }

    @Test func stopsWhenChangeIsSpread() {
        let before = entries(["/r": 10_000, "/r/a": 5_000, "/r/b": 5_000])
        let after = entries(["/r": 13_000, "/r/a": 5_400, "/r/b": 5_400, "/r/c": 2_200])
        let findings = Attribution(before: before, after: after, threshold: 1_000).findings(root: "/r", sign: 1)
        // c 新增 2200 单独达到阈值，占总增长 3000 的大半 → 下钻到 c，剩余的 800 低于阈值不报。
        #expect(findings.map(\.path) == ["/r/c"])
        #expect(findings.first?.status == .added)
    }

    @Test func reportsShrink() {
        let before = entries(["/r": 10_000, "/r/a": 9_000])
        let after = entries(["/r": 2_000, "/r/a": 1_000])
        let findings = Attribution(before: before, after: after, threshold: 1_000).findings(root: "/r", sign: -1)
        #expect(findings.first?.path == "/r/a")
        #expect(findings.first?.delta == -8_000)
    }
}
