import Darwin
import Foundation

/// 用 macOS 的用户不可变标志阻止普通删除和修改。文件所有者仍可自行清除该标志。
/// 清单独立于配置，App 与 CLI 通过同一目录锁串行操作。
public struct FileProtection: Sendable {
    private let storage: String
    private let immutable = UInt32(UF_IMMUTABLE)
    private let manifest = "file-protection.json"

    private let setFlags: @Sendable (Int32, UInt32) -> Int32

    public init(paths: AppPaths) {
        self.init(paths: paths, setFlags: { Darwin.fchflags($0, $1) })
    }

    // 测试可在指定文件注入系统调用失败，验证已完成部分的回滚。
    init(paths: AppPaths, setFlags: @escaping @Sendable (Int32, UInt32) -> Int32) {
        storage = Self.localPath(paths.root)
        self.setFlags = setFlags
    }

    private struct Identity: Codable, Equatable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanos: Int
        let fileLinks: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanos = info.st_birthtimespec.tv_nsec
            fileLinks = info.st_mode & S_IFMT == S_IFREG ? Int(info.st_nlink) : 0
        }
    }

    private struct Entry: Codable {
        let path: String
        let identity: Identity
        let owned: Bool
    }

    private typealias Records = [String: [Entry]]

    /// 仅查询登记的根路径，不把下级或用户原有的 Finder 锁当成独立的保护项。
    public func registeredPaths() throws -> Set<String> {
        try withRecords(create: false, readOnly: true) { _, records in Set(records.keys) }
    }

    public func isRegistered(_ path: String) throws -> Bool {
        try registeredPaths().contains(Self.localPath(path))
    }

    public func ownsLock(_ path: String) -> Bool {
        guard let root = try? checkedPath(path) else { return false }
        return (try? withRecords(create: false, readOnly: true) { _, records in
            guard let first = records[root]?.first, first.path == root else { return false }
            return try withNode(root) { _, info in first.identity == Identity(info) }
        }) ?? false
    }

    public func lock(_ path: String) throws {
        let root = try checkedPath(path)
        try withRecords(create: true) { directory, existing in
            guard !existing.keys.contains(where: { overlaps($0, root) }) else {
                throw MSMError("路径与已有保护项重叠，请先解除已有保护")
            }
            let entries = try snapshot(root)
            var records = existing
            records[root] = entries
            // 在首个变更前持久化原状态，进程中断后仍能按身份恢复。
            try save(records, in: directory)
            var changed: [Entry] = []
            do {
                // 父目录先锁，防止继续增加或替换子项。
                for entry in entries where entry.owned {
                    try change(entry, locking: true, changed: &changed)
                }
                // 预检与加锁之间若有增删或替换，不能把不完整的保护报告为成功。
                let current = try snapshot(root)
                guard entries.count == current.count,
                      zip(entries, current).allSatisfy({ old, new in
                          !new.owned && old.path == new.path && old.identity == new.identity
                      }) else { throw MSMError("保护期间目录内容发生变化：\(root)") }
            } catch {
                let original = error
                let recovery = rollback(changed, locking: false)
                var remaining = existing
                if !recovery.failed.isEmpty {
                    // 只保留确实修改过且未恢复的项。根若已恢复，仅用来核对身份。
                    var pending = recovery.failed
                    if pending.first?.path != root {
                        pending.insert(Entry(path: root, identity: entries[0].identity, owned: false), at: 0)
                    }
                    remaining[root] = pending
                }
                do { try save(remaining, in: directory) }
                catch { throw MSMError("\(original.localizedDescription)；回滚后无法更新清单：\(error.localizedDescription)") }
                if let error = recovery.error {
                    throw MSMError("\(original.localizedDescription)；回滚未完成，已保留清单：\(error.localizedDescription)")
                }
                throw original
            }
        }
    }

    public func unlock(_ path: String) throws {
        let root = try checkedPath(path)
        try withRecords(create: false) { directory, existing in
            guard let entries = existing[root], entries.first?.path == root else {
                throw MSMError("没有本应用登记的保护项：\(root)")
            }
            // 不对同名替换文件、符号链接或越界清单解除保护。先完整核对，再修改。
            for entry in entries {
                guard entry.path.utf8.elementsEqual(PathUtil.normalize(entry.path).utf8),
                      !entry.path.utf8.contains(0), PathUtil.isSameOrAncestor(root, of: entry.path),
                      entry.identity.device == entries[0].identity.device else { throw MSMError("保护清单路径无效") }
                try withNode(entry.path) { _, info in
                    guard entry.identity == Identity(info) else { throw replaced(entry.path) }
                }
            }
            var changed: [Entry] = []
            do {
                for entry in entries.reversed() where entry.owned {
                    try change(entry, locking: false, changed: &changed)
                }
                var records = existing
                records.removeValue(forKey: root)
                try save(records, in: directory)
            } catch {
                let original = error
                if let error = rollback(changed, locking: true).error {
                    throw MSMError("\(original.localizedDescription)；恢复保护未完成，已保留清单：\(error.localizedDescription)")
                }
                throw original
            }
        }
    }

    // MARK: - 文件身份与标志

    private func change(_ entry: Entry, locking: Bool, changed: inout [Entry]) throws {
        try withNode(entry.path) { fd, info in
            guard entry.identity == Identity(info) else { throw replaced(entry.path) }
            let flags = info.st_flags
            if flags & immutable != 0 {
                guard !locking else { throw MSMError("保护标志已被其他程序修改：\(entry.path)") }
            } else if !locking {
                return // 允许重试中断的解锁
            }
            let wanted = locking ? flags | immutable : flags & ~immutable
            guard setFlags(fd, wanted) == 0 else { throw failure("更改保护标志", entry.path) }
            changed.append(entry)
            var result = stat()
            guard fstat(fd, &result) == 0, result.st_flags & immutable == wanted & immutable else {
                throw MSMError("无法确认保护标志：\(entry.path)")
            }
        }
    }

    private func rollback(_ entries: [Entry], locking: Bool) -> (failed: [Entry], error: Error?) {
        var firstError: Error?
        var failed: [Entry] = []
        var restored: [Entry] = []
        for entry in entries.reversed() {
            do { try change(entry, locking: locking, changed: &restored) }
            catch {
                if firstError == nil { firstError = error }
                failed.append(entry)
            }
        }
        return (failed.reversed(), firstError)
    }

    private func snapshot(_ root: String) throws -> [Entry] {
        var entries: [Entry] = []
        // 同一个 inode 的标志会影响所有硬链接。只有全部链接都在本树内才允许修改一次。
        var links: [ino_t: (first: Int, count: Int)] = [:]
        func visit(_ path: String) throws {
            try withNode(path) { fd, info in
                if let first = entries.first {
                    guard info.st_dev == first.identity.device else { throw MSMError("保护范围包含其他挂载卷：\(path)") }
                } else {
                    var parent = stat()
                    guard Darwin.lstat(PathUtil.parent(path), &parent) == 0, parent.st_dev == info.st_dev else {
                        throw MSMError("不能保护挂载点：\(path)")
                    }
                }
                let identity = Identity(info)
                var owned = info.st_flags & immutable == 0
                if identity.fileLinks > 1 {
                    if let seen = links[identity.inode] {
                        owned = false
                        links[identity.inode] = (seen.first, seen.count + 1)
                    } else {
                        links[identity.inode] = (entries.count, 1)
                    }
                }
                entries.append(Entry(path: path, identity: identity, owned: owned))
                guard info.st_mode & S_IFMT == S_IFDIR else { return }
                for name in try children(fd, path) {
                    try visit(PathUtil.join(path, name))
                }
            }
        }
        try visit(root)
        for link in links.values where link.count != entries[link.first].identity.fileLinks {
            throw MSMError("硬链接可能影响其他路径：\(entries[link.first].path)")
        }
        return entries
    }

    private func children(_ fd: Int32, _ path: String) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0 else { throw failure("复制目录描述符", path) }
        guard let dir = fdopendir(copy) else {
            let error = failure("打开目录", path)
            close(copy)
            throw error
        }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let item = readdir(dir) else {
                guard errno == 0 else { throw failure("读取目录", path) }
                return names.sorted()
            }
            let name = withUnsafeBytes(of: item.pointee.d_name) { bytes in
                String(bytes: bytes.prefix(Int(item.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name else { throw MSMError("目录包含无法表示的文件名：\(path)") }
            if name == "." || name == ".." { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure("读取子项", name) }
            // 目录本身的不可变标志保护链接条目，绝不访问链接目标。
            switch info.st_mode & S_IFMT {
            case S_IFLNK: continue
            case S_IFREG, S_IFDIR: names.append(name)
            default: throw MSMError("目录包含特殊文件：\(path)/\(name)")
            }
        }
    }

    private func withNode<T>(_ path: String, _ body: (Int32, stat) throws -> T) throws -> T {
        let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw failure("打开保护路径", path) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failure("核对保护路径", path) }
        switch info.st_mode & S_IFMT {
        case S_IFDIR, S_IFREG: break
        default: throw MSMError("只支持普通文件和目录：\(path)")
        }
        return try body(fd, info)
    }

    // MARK: - 范围与清单

    private static func localPath(_ raw: String) -> String {
        let path = PathUtil.normalize(raw)
        // macOS 的两个固定临时目录别名。其余路径组件均由 O_NOFOLLOW_ANY 检查。
        if path.hasPrefix("/tmp/") || path.hasPrefix("/var/folders/") { return "/private" + path }
        return path
    }

    private func overlaps(_ lhs: String, _ rhs: String) -> Bool {
        let a = lhs.lowercased(), b = rhs.lowercased()
        return PathUtil.isSameOrAncestor(a, of: b) || PathUtil.isSameOrAncestor(b, of: a)
    }

    /// 仅做路径字符串检查。保持与打开文件分离，便于在不接触真实目录时验证保护边界。
    func checkedPath(_ raw: String) throws -> String {
        guard raw.hasPrefix("/") || raw.hasPrefix("~/"), !raw.utf8.contains(0),
              !raw.split(separator: "/").contains("..") else { throw MSMError("请指定明确的绝对路径") }
        let path = Self.localPath(raw)
        let key = path.lowercased()
        let home = PathUtil.home.lowercased()
        let parts = key.split(separator: "/")
        let allowed = PathUtil.isAncestor(home, of: key) || key.hasPrefix("/private/tmp/") ||
            (key.hasPrefix("/private/var/folders/") && parts.count >= 7) ||
            (key.hasPrefix("/volumes/") && parts.count >= 3)
        let broad = ["library", "library/caches", "library/application support", "library/containers",
                     "library/group containers", "library/developer", "desktop", "documents", "downloads",
                     "library/keychains", "library/preferences", "library/mobile documents",
                     "music", "movies", "pictures", ".trash", "code"]
        guard allowed, !broad.contains(where: { key == home + "/" + $0 }),
              !overlaps(path, storage), key != Self.localPath(NSTemporaryDirectory()).lowercased() else {
            throw MSMError("不能保护系统目录、宽范围目录或应用数据目录：\(path)")
        }
        return path
    }

    private func openStorage(create: Bool) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let existing = open(storage, flags)
        if existing >= 0 { return existing }
        guard create && errno == ENOENT else { throw failure("打开保护清单目录", storage) }
        // 逐级打开再创建，避免通过中间符号链接在其他目录写入。
        var fd = open("/", flags)
        guard fd >= 0 else { throw failure("打开根目录", storage) }
        for name in storage.split(separator: "/").map(String.init) {
            var child = openat(fd, name, flags)
            if child < 0 && errno == ENOENT {
                if mkdirat(fd, name, 0o700) == 0 || errno == EEXIST {
                    child = openat(fd, name, flags)
                }
            }
            if child < 0 {
                let error = failure("打开保护清单目录", storage)
                close(fd)
                throw error
            }
            close(fd)
            fd = child
        }
        return fd
    }

    private func withRecords<T>(create: Bool, readOnly: Bool = false, _ body: (Int32, Records) throws -> T) throws -> T {
        let dir = try openStorage(create: create)
        defer { close(dir) }
        // 清单始终原子替换，UI 查询不必等待长时间的递归加锁。
        guard readOnly || flock(dir, LOCK_EX) == 0 else { throw failure("锁定保护清单", storage) }
        let fd = openat(dir, manifest, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            guard errno == ENOENT else { throw failure("打开保护清单", storage) }
            return try body(dir, [:])
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1 else { throw MSMError("保护清单文件不安全") }
        let records = try JSONDecoder().decode(Records.self, from: file.readToEnd() ?? Data())
        return try body(dir, records)
    }

    private func save(_ records: Records, in directory: Int32) throws {
        let data = try JSONEncoder().encode(records)
        let temp = ".protection-" + UUID().uuidString
        let fd = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("创建保护清单", storage) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? file.close()
            unlinkat(directory, temp, 0)
        }
        try file.write(contentsOf: data)
        try file.synchronize()
        guard renameat(directory, temp, directory, manifest) == 0 else { throw failure("保存保护清单", storage) }
    }

    private func failure(_ action: String, _ path: String) -> MSMError {
        let code = errno
        return MSMError("\(action)失败：\(path)（\(String(cString: strerror(code)))）")
    }

    private func replaced(_ path: String) -> MSMError {
        MSMError("文件身份已变化，拒绝修改保护标志：\(path)")
    }
}
