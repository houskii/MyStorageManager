import Darwin
import Foundation
import Testing
@testable import MSMCore

@Suite struct FileProtectionTests {
    private let immutable = UInt32(UF_IMMUTABLE)

    /// 每例都用新建的独立目录。清理不依赖被测清单，断言失败也会撤销临时标志。
    private final class Sandbox {
        let root: String
        let paths: AppPaths
        var protection: FileProtection { FileProtection(paths: paths) }
        var tree: String { root + "/tree" }
        var folder: String { tree + "/.child" }
        var leaf: String { folder + "/file" }
        var outside: String { root + "/other" }

        init() throws {
            root = "/private/tmp/msm-protection-test-" + UUID().uuidString
            paths = AppPaths(root: root + "/data")
            guard mkdir(root, 0o700) == 0 else { throw MSMError("无法创建临时目录") }
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            for file in [leaf, outside] { try Data("test".utf8).write(to: URL(fileURLWithPath: file)) }
        }

        deinit {
            let fm = FileManager.default
            if let enumerator = fm.enumerator(atPath: root) {
                for case let name as String in enumerator {
                    let path = root + "/" + name
                    let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW_ANY | O_CLOEXEC)
                    if fd < 0 { continue }
                    var info = stat()
                    if fstat(fd, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0 {
                        #expect(fchflags(fd, info.st_flags & ~UInt32(UF_IMMUTABLE)) == 0)
                    }
                    close(fd)
                }
            }
            do { try fm.removeItem(atPath: root) }
            catch { Issue.record("未能清理隔离目录 \(root)：\(error)") }
        }

        func flags(_ path: String) throws -> UInt32 {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw MSMError("找不到测试文件：\(path)") }
            return info.st_flags
        }

        func mark(_ path: String, _ flags: UInt32) throws {
            let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw MSMError("无法打开测试文件") }
            defer { close(fd) }
            guard fchflags(fd, flags) == 0 else { throw MSMError("无法设置临时标志") }
        }

        func rm(_ path: String, recursive: Bool = false) throws -> Int32 {
            guard path == tree || path == leaf || path == outside else { throw MSMError("非测试目标") }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/rm")
            process.arguments = [recursive ? "-rf" : "-f", path]
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
    }

    @Test func directoryAndDescendantResistRealRM() throws {
        let box = try Sandbox()
        try box.protection.lock(box.tree)
        #expect(box.protection.ownsLock(box.tree))
        #expect(!box.protection.ownsLock(box.leaf))
        for path in [box.tree, box.folder, box.leaf] {
            #expect(try box.flags(path) & immutable != 0)
        }
        #expect(try box.rm(box.leaf) != 0)
        #expect(try box.rm(box.tree, recursive: true) != 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: box.leaf)) == Data("test".utf8))
        #expect(!FileManager.default.fileExists(atPath: box.paths.config))
        try FileProtection(paths: box.paths).unlock(box.tree)
        #expect(!box.protection.ownsLock(box.tree))
        for path in [box.tree, box.folder, box.leaf] {
            #expect(try box.flags(path) & immutable == 0)
        }
        #expect(try box.rm(box.tree, recursive: true) == 0)
    }

    @Test func filePreservesOtherFlags() throws {
        let box = try Sandbox()
        let original = try box.flags(box.leaf) | UInt32(UF_HIDDEN)
        try box.mark(box.leaf, original)
        try box.protection.lock(box.leaf)
        #expect(try box.flags(box.leaf) == original | immutable)
        #expect(try box.rm(box.leaf) != 0)
        try box.protection.unlock(box.leaf)
        #expect(try box.flags(box.leaf) == original)
        #expect(try box.rm(box.leaf) == 0)
    }

    @Test func retainsPreexistingImmutableAndIgnoresSymlinks() throws {
        let box = try Sandbox()
        let link = box.tree + "/link"
        #expect(symlink(box.outside, link) == 0)
        #expect(symlink(box.folder, box.root + "/alias") == 0)
        try box.mark(box.leaf, immutable)
        #expect(throws: (any Error).self) { try box.protection.unlock(box.leaf) }
        #expect(throws: (any Error).self) { try box.protection.lock(link) }
        #expect(throws: (any Error).self) { try box.protection.lock(box.root + "/alias/file") }
        try box.protection.lock(box.tree)
        #expect(try box.flags(box.outside) & immutable == 0)
        #expect(try box.flags(link) & immutable == 0)
        #expect(throws: (any Error).self) { try box.protection.lock(box.folder) }
        try box.protection.unlock(box.tree)
        #expect(try box.flags(box.leaf) & immutable != 0)
        #expect(try box.flags(box.folder) & immutable == 0)
        #expect(try box.flags(box.outside) & immutable == 0)
    }

    @Test func rejectsReplacedFileWithoutClearingItsFlag() throws {
        let box = try Sandbox()
        try box.protection.lock(box.leaf)
        try box.mark(box.leaf, 0)
        let saved = box.leaf + ".original"
        try FileManager.default.moveItem(atPath: box.leaf, toPath: saved)
        try FileManager.default.moveItem(atPath: box.outside, toPath: box.leaf)
        try box.mark(box.leaf, immutable)
        #expect(!box.protection.ownsLock(box.leaf))
        #expect(throws: (any Error).self) { try box.protection.unlock(box.leaf) }
        #expect(try box.flags(box.leaf) & immutable != 0)
        try box.mark(box.leaf, 0)
        try FileManager.default.moveItem(atPath: box.leaf, toPath: box.outside)
        try FileManager.default.moveItem(atPath: saved, toPath: box.leaf)
        try box.protection.unlock(box.leaf)
        #expect(!box.protection.ownsLock(box.leaf))
    }

    @Test func rejectsDataDirectoryAncestorsAndLinkedFiles() throws {
        let box = try Sandbox()
        #expect(throws: (any Error).self) { try box.protection.lock(box.root) }
        #expect(throws: (any Error).self) { try box.protection.lock(box.paths.root) }
        try FileManager.default.linkItem(atPath: box.outside, toPath: box.tree + "/hard")
        #expect(throws: (any Error).self) { try box.protection.lock(box.tree) }
        #expect(!box.protection.ownsLock(box.tree))
        for path in [box.tree, box.folder, box.leaf, box.outside] {
            #expect(try box.flags(path) & immutable == 0)
        }
    }

    @Test func partialLockAndUnlockRollBack() throws {
        let box = try Sandbox()
        // 锁定和解除都在中间目录失败，分别检查已修改的根目录和叶子文件。
        var folder = stat()
        try #require(lstat(box.folder, &folder) == 0)
        let inode = folder.st_ino
        let interrupted = FileProtection(paths: box.paths) { fd, wanted in
            var info = stat()
            if fstat(fd, &info) == 0 && info.st_ino == inode {
                errno = EPERM
                return -1
            }
            return fchflags(fd, wanted)
        }
        #expect(throws: (any Error).self) { try interrupted.lock(box.tree) }
        #expect(!box.protection.ownsLock(box.tree))
        for path in [box.tree, box.folder, box.leaf] {
            #expect(try box.flags(path) & immutable == 0)
        }
        try box.protection.lock(box.tree)
        #expect(throws: (any Error).self) { try interrupted.unlock(box.tree) }
        #expect(box.protection.ownsLock(box.tree))
        for path in [box.tree, box.folder, box.leaf] {
            #expect(try box.flags(path) & immutable != 0)
        }
        try box.protection.unlock(box.tree)
    }

    @Test func corruptOrForeignManifestCannotUnlock() throws {
        let box = try Sandbox()
        try box.protection.lock(box.tree)
        let foreign = FileProtection(paths: AppPaths(root: box.root + "/foreign"))
        #expect(!foreign.ownsLock(box.tree))
        #expect(throws: (any Error).self) { try foreign.unlock(box.tree) }
        let manifest = URL(fileURLWithPath: box.paths.root + "/file-protection.json")
        let original = try Data(contentsOf: manifest)
        try Data("bad".utf8).write(to: manifest, options: .atomic)
        #expect(throws: (any Error).self) { try box.protection.unlock(box.tree) }
        #expect(try box.flags(box.leaf) & immutable != 0)
        try original.write(to: manifest, options: .atomic)
        try box.protection.unlock(box.tree)
    }

    @Test func internalHardLinksAndSeparateRoots() throws {
        let box = try Sandbox()
        let second = box.tree + "/second"
        try FileManager.default.linkItem(atPath: box.leaf, toPath: second)
        try box.protection.lock(box.tree)
        try box.protection.lock(box.outside)
        #expect(try box.flags(second) & immutable != 0)
        #expect(try box.flags(box.leaf) & immutable != 0)
        try box.protection.unlock(box.tree)
        #expect(try box.flags(second) & immutable == 0)
        #expect(try box.flags(box.leaf) & immutable == 0)
        #expect(try box.flags(box.outside) & immutable != 0)
        #expect(box.protection.ownsLock(box.outside))
        try box.protection.unlock(box.outside)
    }

    @Test func storageSymlinkNeverReceivesManifest() throws {
        let box = try Sandbox()
        let alias = box.root + "/alias"
        try #require(symlink(box.tree, alias) == 0)
        let store = FileProtection(paths: AppPaths(root: alias + "/new"))
        #expect(throws: (any Error).self) { try store.lock(box.outside) }
        #expect(!FileManager.default.fileExists(atPath: box.tree + "/new"))
        #expect(try box.flags(box.outside) & immutable == 0)
    }

    @Test func failedRollbackLeavesRecoveryManifest() throws {
        let box = try Sandbox()
        var rootInfo = stat()
        try #require(lstat(box.tree, &rootInfo) == 0)
        let rootInode = rootInfo.st_ino
        let interrupted = FileProtection(paths: box.paths) { fd, wanted in
            var info = stat()
            if fstat(fd, &info) == 0 && info.st_ino == rootInode && wanted & UInt32(UF_IMMUTABLE) != 0 {
                return fchflags(fd, wanted)
            }
            errno = EPERM
            return -1
        }
        #expect(throws: (any Error).self) { try interrupted.lock(box.tree) }
        #expect(box.protection.ownsLock(box.tree))
        #expect(try box.flags(box.tree) & immutable != 0)
        #expect(try box.flags(box.folder) & immutable == 0)
        // 此项从未被应用改动，恢复时不能清除用户随后加上的锁。
        try box.mark(box.folder, immutable)
        try box.protection.unlock(box.tree)
        #expect(try box.flags(box.tree) & immutable == 0)
        #expect(try box.flags(box.folder) & immutable != 0)
    }

    @Test func rejectsBroadRootsWithoutOpeningAnything() throws {
        let box = try Sandbox()
        for path in ["", ".", "/", "/Users", "/System", "/private/tmp", "/tmp", "/Volumes",
                     "/Volumes/Example", "~", "~/Library", "~/Desktop", "~/Downloads", "~/Documents",
                     "~/Library/Application Support", box.root + "/tree/..", box.tree + "\0/file",
                     box.paths.root, box.paths.database] {
            #expect(throws: (any Error).self) { try box.protection.checkedPath(path) }
        }
        #expect(try box.protection.checkedPath(box.leaf) == box.leaf)
        #expect(!FileManager.default.fileExists(atPath: box.paths.root))
    }

    @Test func concurrentWritersPreserveBothRecords() async throws {
        let box = try Sandbox()
        let a = box.protection, b = box.protection
        let tree = box.tree, outside = box.outside
        async let first: Void = a.lock(tree)
        async let second: Void = b.lock(outside)
        _ = try await (first, second)
        #expect(box.protection.ownsLock(tree))
        #expect(box.protection.ownsLock(outside))
        try a.unlock(outside)
        try b.unlock(tree)
        #expect(try box.flags(tree) & immutable == 0)
        #expect(try box.flags(outside) & immutable == 0)
    }
}
