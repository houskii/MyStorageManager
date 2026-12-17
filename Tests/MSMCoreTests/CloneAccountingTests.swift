import Darwin
import Foundation
@testable import MSMCore
import Testing

/// APFS 克隆共享数据块：按分配大小逐个相加会把同一份数据算很多遍（Chrome 的 code_sign_clone 曾因此虚增 165 GB）。
@Suite struct CloneAccountingTests {
    private let mib = 1_048_576

    private func randomFile(_ fixture: Fixture, _ relative: String, bytes: Int) throws -> String {
        let path = fixture.path(relative)
        try FileManager.default.createDirectory(atPath: PathUtil.parent(path), withIntermediateDirectories: true)
        var data = Data(count: bytes)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, bytes) }
        FileManager.default.createFile(atPath: path, contents: data)
        return path
    }

    private func clone(_ fixture: Fixture, _ source: String, to relative: String) throws {
        let target = fixture.path(relative)
        try FileManager.default.createDirectory(atPath: PathUtil.parent(target), withIntermediateDirectories: true)
        #expect(clonefile(source, target, 0) == 0, "clonefile 失败：\(errno)")
    }

    @Test func pureClonesAreCountedOnce() throws {
        let fixture = try Fixture()
        let source = try randomFile(fixture, "tree/src.bin", bytes: 4 * mib)
        try clone(fixture, source, to: "tree/a/c1.bin")
        try clone(fixture, source, to: "tree/b/c2.bin")
        try clone(fixture, source, to: "tree/b/c3.bin")

        let engine = try fixture.engine()
        let outcome = try engine.scanner.scan(path: fixture.path("tree"))
        // 4 份纯克隆共享同一份 4 MiB 数据：合计应约为 4 MiB，而不是 16 MiB。
        #expect(abs(outcome.totalBytes - Int64(4 * mib)) < 64 * 1024, "合计 \(outcome.totalBytes)")
        #expect(abs((TreeScanner.measure(fixture.path("tree"))?.bytes ?? 0) - Int64(4 * mib)) < 64 * 1024)
    }

    @Test func modifiedCloneCountsOnlyItsPrivateBlocks() throws {
        let fixture = try Fixture()
        let source = try randomFile(fixture, "tree/src.bin", bytes: 4 * mib)
        try clone(fixture, source, to: "tree/same.bin")
        try clone(fixture, source, to: "tree/edited.bin")
        // 改写 edited.bin 开头 1 MiB：这部分写时复制成独占块，其余 3 MiB 仍与 src/same 共享。
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: fixture.path("tree/edited.bin")))
        var patch = Data(count: mib)
        patch.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, mib) }
        try handle.write(contentsOf: patch)
        try handle.synchronize()
        try handle.close()

        let engine = try fixture.engine()
        let outcome = try engine.scanner.scan(path: fixture.path("tree"))
        // 实际占用：共享的 4 MiB + edited 独占的 1 MiB。
        #expect(abs(outcome.totalBytes - Int64(5 * mib)) < 64 * 1024, "合计 \(outcome.totalBytes)")
    }

    @Test func plainFilesAndHardLinksKeepTheirOldAccounting() throws {
        let fixture = try Fixture()
        let file = try randomFile(fixture, "tree/plain.bin", bytes: 2 * mib)
        #expect(link(file, fixture.path("tree/link.bin")) == 0)
        let engine = try fixture.engine()
        let outcome = try engine.scanner.scan(path: fixture.path("tree"))
        let du = Shell.run("du", ["-sk", fixture.path("tree")]).output.split(separator: "\t").first.flatMap { Int64($0) }
        #expect(outcome.totalBytes == (du ?? -1) * 1024)
    }
}
