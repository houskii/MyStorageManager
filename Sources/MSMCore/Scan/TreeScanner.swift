import Darwin
import Foundation

public struct NodeFlags: OptionSet, Sendable, Hashable {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }

    /// 无权限读取。
    public static let denied = NodeFlags(rawValue: 1 << 0)
    /// 按隐私或跳过名单未扫描。
    public static let skipped = NodeFlags(rawValue: 1 << 1)
    /// 其他卷的挂载点，不跨卷统计。
    public static let mountPoint = NodeFlags(rawValue: 1 << 2)
    /// 目录下有 .git（目录或文件），即 git 工作区根。
    public static let gitRoot = NodeFlags(rawValue: 1 << 3)
    /// .git 是文件：linked worktree 或 submodule。
    public static let gitLink = NodeFlags(rawValue: 1 << 4)
    /// 其他读取错误。
    public static let error = NodeFlags(rawValue: 1 << 5)
}

public struct BigFile: Codable, Hashable, Sendable {
    public var name: String
    public var bytes: Int64
    public var modified: Int64
}

/// 扫描期间的内存节点，只表示目录；文件只汇总进 ownBytes，大文件单独保留。
public final class ScanNode {
    public let name: String
    /// 目录 inode：同名目录被整体替换（改名交换）时用来识别。
    public var ino: UInt64 = 0
    public var children: [ScanNode] = []
    public var ownBytes: Int64 = 0
    public var ownFiles: Int64 = 0
    public var mtime: Int64
    public var newest: Int64 = 0
    public var flags: NodeFlags = []
    public var bigFiles: [BigFile] = []
    public var totalBytes: Int64 = 0
    public var totalFiles: Int64 = 0
    public var totalDirs: Int64 = 0
    public fileprivate(set) var directoriesRead: Int64 = 0

    init(name: String, mtime: Int64) {
        self.name = name
        self.mtime = mtime
    }
}

public struct ScanOptions: Sendable {
    /// 这些绝对路径不进入（隐私目录、用户排除项）。
    public var skipPaths: Set<String> = []
    /// 达到该大小的文件会单独记录，便于下钻时看到大文件。
    public var bigFileThreshold: Int64 = 1_000_000
    public var fullIndexPaths: Set<String> = []

    func fileThreshold(in path: String) -> Int64 {
        fullIndexPaths.contains { PathUtil.isSameOrAncestor($0, of: path) } ? 0 : bigFileThreshold
    }

    var shallow = false
    public var threads: Int = min(16, max(4, ProcessInfo.processInfo.activeProcessorCount))

    public init(skipPaths: Set<String> = [], bigFileThreshold: Int64 = 1_000_000) {
        self.skipPaths = skipPaths
        self.bigFileThreshold = bigFileThreshold
    }
}

public struct ScanProgress: Sendable {
    public var directories: Int64 = 0
    public var files: Int64 = 0
    public var bytes: Int64 = 0
    public var elapsed: TimeInterval = 0
    public var phase: String = ""
    /// 增量刷新时“第几个 / 共几个”要处理的目录；总数未知时为 0。
    public var step: Int = 0
    public var steps: Int = 0
    /// 正在处理的目录。
    public var current: String?

    public init(
        directories: Int64 = 0, files: Int64 = 0, bytes: Int64 = 0, elapsed: TimeInterval = 0, phase: String = "",
        step: Int = 0, steps: Int = 0, current: String? = nil
    ) {
        self.directories = directories
        self.files = files
        self.bytes = bytes
        self.elapsed = elapsed
        self.phase = phase
        self.step = step
        self.steps = steps
        self.current = current
    }
}

public struct ScanCancelled: Error {}

/// 多线程目录树扫描器。工作队列为 LIFO（深度优先），内存中只保存待处理的目录。
public final class TreeScanner {
    public let options: ScanOptions
    private let cancelFlag = Locked(false)

    public init(options: ScanOptions = ScanOptions()) {
        self.options = options
    }

    public func cancel() { cancelFlag.withValue { $0 = true } }

    public func scan(
        path rawPath: String,
        rootName: String? = nil,
        progress: ((ScanProgress) -> Void)? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> ScanNode {
        let path = PathUtil.normalize(rawPath)
        guard let info = FileStat.lstat(path) else {
            throw MSMError("路径不存在：\(path)")
        }
        let root = ScanNode(name: rootName ?? path, mtime: info.modified)
        root.ino = info.inode
        guard info.isDirectory else {
            root.ownBytes = info.allocatedBytes
            root.ownFiles = 1
            Self.computeTotals(root)
            return root
        }

        let started = Date()
        let queue = WorkQueue()
        let shared = Locked(ScanProgress())
        let device = info.device
        let skip = options.skipPaths
        let options = self.options
        queue.push([(root, path)])

        let group = DispatchGroup()
        for _ in 0..<options.threads {
            group.enter()
            let thread = Thread {
                defer { group.leave() }
                let reader = DirectoryReader()
                var local = ScanProgress()
                var sinceFlush = 0
                while let (node, nodePath) = queue.pop() {
                    let threshold = options.fileThreshold(in: nodePath)
                    var pending: [(ScanNode, String)] = []
                    let status = reader.read(nodePath) { entry in
                        switch entry.kind {
                        case .directory:
                            let childPath = PathUtil.join(nodePath, entry.name)
                            let child = ScanNode(name: entry.name, mtime: entry.modified)
                            child.ino = entry.inode
                            node.children.append(child)
                            if entry.name == ".git" { node.flags.insert(.gitRoot) }
                            // getattrlistbulk 对挂载点（如 /dev）可能返回父卷的 devID；浅扫或根目录一级子项用 lstat 核实真实设备号。
                            let realDevice = (options.shallow || nodePath == "/") ? (FileStat.lstat(childPath)?.device ?? entry.device) : entry.device
                            if realDevice != device {
                                child.flags.insert(.mountPoint)
                            } else if skip.contains(childPath) {
                                child.flags.insert(.skipped)
                            } else if options.shallow {
                                child.flags.insert(.pendingBatch)
                            } else {
                                pending.append((child, childPath))
                            }
                        default:
                            let size = Self.chargedBytes(entry)
                            node.ownBytes += size
                            node.ownFiles += 1
                            if entry.modified > node.newest { node.newest = entry.modified }
                            if size >= threshold {
                                node.bigFiles.append(BigFile(name: entry.name, bytes: size, modified: entry.modified))
                            }
                            if entry.name == ".git" { node.flags.formUnion([.gitRoot, .gitLink]) }
                        }
                    }
                    if status == EACCES || status == EPERM {
                        node.flags.insert(.denied)
                    } else if status != 0 && !(node !== root && (status == ENOENT || status == ENOTDIR)) {
                        node.flags.insert(.error)
                    }
                    local.directories += 1
                    local.files += node.ownFiles
                    local.bytes += node.ownBytes
                    sinceFlush += 1
                    if sinceFlush >= 64 {
                        shared.withValue {
                            $0.directories += local.directories
                            $0.files += local.files
                            $0.bytes += local.bytes
                        }
                        local = ScanProgress()
                        sinceFlush = 0
                    }
                    queue.finish(adding: pending)
                }
                shared.withValue {
                    $0.directories += local.directories
                    $0.files += local.files
                    $0.bytes += local.bytes
                }
            }
            thread.stackSize = 1 << 20
            thread.start()
        }

        while group.wait(timeout: .now() + 0.2) == .timedOut {
            if cancelFlag.withValue({ $0 }) || (isCancelled?() ?? false) {
                queue.cancel()
            }
            if let progress {
                var snapshot = shared.withValue { $0 }
                snapshot.elapsed = Date().timeIntervalSince(started)
                snapshot.phase = "扫描"
                progress(snapshot)
            }
        }
        if queue.isCancelled || cancelFlag.withValue({ $0 }) || isCancelled?() == true { throw ScanCancelled() }
        root.directoriesRead = shared.withValue { $0.directories }
        Self.computeTotals(root)
        return root
    }

    /// 一个文件计入多少字节。规则都只看文件自身的属性、不依赖扫描顺序，全量扫描和增量重读口径一致：
    /// - 硬链接按链接数分摊（pnpm 等硬链接缓存不会被重复计算）。
    /// - APFS 纯克隆（共享全部块，例如 Chrome 的 code_sign_clone）按克隆数分摊：106 份同一数据只算 1 份。
    /// - 改过的克隆只算独占部分；共享的块由仍完整共享它们的那组克隆计入。
    /// 分摊对象有一部分在扫描范围外时，只计入范围内的份额。
    static func chargedBytes(_ entry: DirectoryEntry) -> Int64 {
        guard entry.kind == .file else { return entry.allocatedBytes }
        if entry.mayShareBlocks, let privateBytes = entry.privateBytes {
            if entry.sharesAllBlocks {
                return entry.allocatedBytes / Int64(max(1, entry.cloneRefCount))
            }
            return min(max(0, privateBytes), entry.allocatedBytes)
        }
        guard entry.linkCount > 1 else { return entry.allocatedBytes }
        return entry.allocatedBytes / Int64(entry.linkCount)
    }

    /// 后序遍历汇总；用显式栈避免深目录导致的栈溢出。
    public static func computeTotals(_ root: ScanNode) {
        var stack: [(ScanNode, Bool)] = [(root, false)]
        while let (node, visited) = stack.popLast() {
            if visited {
                var bytes = node.ownBytes
                var files = node.ownFiles
                var dirs: Int64 = 0
                var newest = max(node.newest, node.mtime)
                for child in node.children {
                    bytes += child.totalBytes
                    files += child.totalFiles
                    dirs += child.totalDirs + 1
                    newest = max(newest, child.newest)
                }
                node.totalBytes = bytes
                node.totalFiles = files
                node.totalDirs = dirs
                node.newest = newest
            } else {
                stack.append((node, true))
                for child in node.children { stack.append((child, false)) }
            }
        }
    }

    /// 只要总大小时用的便捷方法。
    public static func measure(_ path: String, skip: Set<String> = []) -> (bytes: Int64, files: Int64, newest: Int64)? {
        guard FileStat.exists(path) else { return nil }
        let scanner = TreeScanner(options: ScanOptions(skipPaths: skip, bigFileThreshold: .max))
        guard let node = try? scanner.scan(path: path) else { return nil }
        return (node.totalBytes, node.totalFiles, node.newest)
    }
}

private final class WorkQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var stack: [(ScanNode, String)] = []
    private var active = 0
    private var cancelled = false

    var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    func push(_ items: [(ScanNode, String)]) {
        condition.lock()
        stack.append(contentsOf: items)
        condition.broadcast()
        condition.unlock()
    }

    func pop() -> (ScanNode, String)? {
        condition.lock()
        defer { condition.unlock() }
        while stack.isEmpty, active > 0, !cancelled {
            condition.wait()
        }
        if cancelled || stack.isEmpty {
            condition.broadcast()
            return nil
        }
        active += 1
        return stack.removeLast()
    }

    func finish(adding items: [(ScanNode, String)]) {
        condition.lock()
        stack.append(contentsOf: items)
        active -= 1
        if !items.isEmpty || (stack.isEmpty && active == 0) {
            condition.broadcast()
        }
        condition.unlock()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        stack.removeAll()
        condition.broadcast()
        condition.unlock()
    }
}
