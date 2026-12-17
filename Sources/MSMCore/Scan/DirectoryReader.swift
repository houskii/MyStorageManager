import Darwin
import Foundation

public enum EntryKind: UInt8, Sendable {
    case file, directory, symlink, other
}

public struct DirectoryEntry {
    public var name: String
    public var kind: EntryKind
    /// 实际占用的磁盘空间（与 du 口径一致）。
    public var allocatedBytes: Int64
    public var logicalBytes: Int64
    public var modified: Int64
    public var inode: UInt64
    public var linkCount: UInt32
    public var device: Int32
    public var flags: UInt32
    /// APFS：删除后能立即释放的字节（不含与克隆或快照共享的块）。文件系统不支持时为 nil。
    public var privateBytes: Int64? = nil
    /// APFS 扩展标记（EF_MAY_SHARE_BLOCKS 等）。
    public var extFlags: UInt64 = 0
    /// APFS：共享这份数据的完整克隆数（包括自己）。
    public var cloneRefCount: UInt32 = 0

    /// 可能与其他文件共享块（APFS 克隆）。
    public var mayShareBlocks: Bool { extFlags & 0x1 != 0 }
    /// 与其他文件共享全部块（纯克隆）。
    public var sharesAllBlocks: Bool { extFlags & 0x40 != 0 }
}

/// 基于 getattrlistbulk 的目录读取器：一次系统调用批量返回条目及其大小、时间、inode，
/// 比逐个 stat 快一个数量级。每个线程持有一个实例（内部缓冲区不可共享）。
public final class DirectoryReader {
    private enum Common {
        static let name: UInt32 = 0x0000_0001
        static let devID: UInt32 = 0x0000_0002
        static let objType: UInt32 = 0x0000_0008
        static let modTime: UInt32 = 0x0000_0400
        static let flags: UInt32 = 0x0004_0000
        static let fileID: UInt32 = 0x0200_0000
        static let returnedAttrs: UInt32 = 0x8000_0000
    }

    private enum File {
        static let linkCount: UInt32 = 0x0000_0001
        static let totalSize: UInt32 = 0x0000_0002
        static let allocSize: UInt32 = 0x0000_0004
    }

    /// 扩展通用属性（放在 forkattr 里，需要 FSOPT_ATTR_CMN_EXTENDED），用来识别 APFS 克隆。
    private enum Extended {
        static let privateSize: UInt32 = 0x0000_0008
        static let extFlags: UInt32 = 0x0000_0200
        static let cloneRefCount: UInt32 = 0x0000_1000
        static let option: UInt64 = 0x0000_0020
    }

    private static let vReg: UInt32 = 1
    private static let vDir: UInt32 = 2
    private static let vLnk: UInt32 = 5

    private let bufferSize = 256 * 1024
    private let buffer: UnsafeMutableRawPointer
    /// 某些文件系统（非 APFS）不认扩展属性：遇到 EINVAL 后本实例不再请求。
    private var requestExtended = true

    public init() {
        buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
    }

    deinit { buffer.deallocate() }

    /// 读取目录的直接子项。成功返回 0，失败返回 errno。
    @discardableResult
    public func read(_ path: String, _ body: (DirectoryEntry) -> Void) -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 { return errno }
        defer { close(fd) }

        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = Common.returnedAttrs | Common.name | Common.devID | Common.objType | Common.modTime | Common.flags | Common.fileID
        list.fileattr = File.linkCount | File.totalSize | File.allocSize

        while true {
            var options = UInt64(FSOPT_NOFOLLOW)
            if requestExtended {
                list.forkattr = Extended.privateSize | Extended.extFlags | Extended.cloneRefCount
                options |= Extended.option
            } else {
                list.forkattr = 0
            }
            let count = withUnsafeMutablePointer(to: &list) { pointer in
                getattrlistbulk(fd, pointer, buffer, bufferSize, options)
            }
            if count == 0 { return 0 }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EINVAL, requestExtended {
                    requestExtended = false
                    continue
                }
                return errno
            }
            var entryStart = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entryStart.load(as: UInt32.self))
                if let entry = Self.parse(entryStart) { body(entry) }
                entryStart += length
            }
        }
    }

    private static func parse(_ start: UnsafeRawPointer) -> DirectoryEntry? {
        var cursor = start + MemoryLayout<UInt32>.size
        let returnedCommon = cursor.loadUnaligned(as: UInt32.self)
        let returnedFile = cursor.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
        let returnedExtended = cursor.loadUnaligned(fromByteOffset: 16, as: UInt32.self)
        cursor += 20 // attribute_set_t

        var name = ""
        if returnedCommon & Common.name != 0 {
            let offset = Int(cursor.loadUnaligned(as: Int32.self))
            let length = Int(cursor.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            if length > 1 {
                name = String(decoding: UnsafeRawBufferPointer(start: cursor + offset, count: length - 1), as: UTF8.self)
            }
            cursor += 8
        }
        guard !name.isEmpty else { return nil }

        var device: Int32 = 0
        if returnedCommon & Common.devID != 0 {
            device = cursor.loadUnaligned(as: Int32.self)
            cursor += 4
        }
        var objectType: UInt32 = 0
        if returnedCommon & Common.objType != 0 {
            objectType = cursor.loadUnaligned(as: UInt32.self)
            cursor += 4
        }
        var modified: Int64 = 0
        if returnedCommon & Common.modTime != 0 {
            modified = Int64(cursor.loadUnaligned(as: Int.self))
            cursor += MemoryLayout<timespec>.size
        }
        var flags: UInt32 = 0
        if returnedCommon & Common.flags != 0 {
            flags = cursor.loadUnaligned(as: UInt32.self)
            cursor += 4
        }
        var inode: UInt64 = 0
        if returnedCommon & Common.fileID != 0 {
            inode = cursor.loadUnaligned(as: UInt64.self)
            cursor += 8
        }

        var linkCount: UInt32 = 1
        var logical: Int64 = 0
        var allocated: Int64 = 0
        if returnedFile & File.linkCount != 0 {
            linkCount = cursor.loadUnaligned(as: UInt32.self)
            cursor += 4
        }
        if returnedFile & File.totalSize != 0 {
            logical = cursor.loadUnaligned(as: Int64.self)
            cursor += 8
        }
        if returnedFile & File.allocSize != 0 {
            allocated = cursor.loadUnaligned(as: Int64.self)
            cursor += 8
        }
        // 扩展属性紧跟在文件属性之后，按位序排列。
        var privateBytes: Int64?
        var extFlags: UInt64 = 0
        var cloneRefCount: UInt32 = 0
        if returnedExtended & Extended.privateSize != 0 {
            privateBytes = cursor.loadUnaligned(as: Int64.self)
            cursor += 8
        }
        if returnedExtended & Extended.extFlags != 0 {
            extFlags = cursor.loadUnaligned(as: UInt64.self)
            cursor += 8
        }
        if returnedExtended & Extended.cloneRefCount != 0 {
            cloneRefCount = cursor.loadUnaligned(as: UInt32.self)
            cursor += 4
        }

        let kind: EntryKind
        switch objectType {
        case vReg: kind = .file
        case vDir: kind = .directory
        case vLnk: kind = .symlink
        default: kind = .other
        }
        return DirectoryEntry(
            name: name,
            kind: kind,
            allocatedBytes: allocated,
            logicalBytes: logical,
            modified: modified,
            inode: inode,
            linkCount: linkCount,
            device: device,
            flags: flags,
            privateBytes: privateBytes,
            extFlags: extFlags,
            cloneRefCount: cloneRefCount
        )
    }
}

public enum FileStat {
    public struct Info {
        public var isDirectory: Bool
        public var isSymlink: Bool
        public var device: Int32
        public var modified: Int64
        public var allocatedBytes: Int64
        public var inode: UInt64
    }

    public static func lstat(_ path: String) -> Info? {
        var info = stat()
        guard Darwin.lstat(path, &info) == 0 else { return nil }
        let type = info.st_mode & S_IFMT
        return Info(
            isDirectory: type == S_IFDIR,
            isSymlink: type == S_IFLNK,
            device: info.st_dev,
            modified: Int64(info.st_mtimespec.tv_sec),
            allocatedBytes: Int64(info.st_blocks) * 512,
            inode: UInt64(info.st_ino)
        )
    }

    public static func exists(_ path: String) -> Bool { lstat(path) != nil }

    /// 解析符号链接后的真实路径；路径不存在时返回 nil。
    public static func realPath(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard Darwin.realpath(path, &buffer) != nil else { return nil }
        return String(cString: buffer)
    }
}
