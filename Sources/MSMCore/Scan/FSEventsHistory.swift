import CoreServices
import Foundation

/// 回放 FSEvents 历史：macOS 为每个卷持久记录目录级变更，
/// 拿上次扫描时的事件 ID 就能知道之后哪些目录变过，只重读这些目录。
public enum FSEventsHistory {
    public struct Change: Hashable, Sendable {
        public var path: String
        /// 事件被合并或丢失，需要递归重扫该目录。
        public var recursive: Bool
        public var dropped: Bool = false
    }

    public struct Result: Sendable {
        public var changes: [Change]
        /// 事件 ID 回绕或根目录被替换，只能全量重扫。
        public var requiresFullRescan: Bool
        public var eventCount: Int
    }

    private static let mustScanSubDirs: UInt32 = 0x0000_0001
    private static let userDropped: UInt32 = 0x0000_0002
    private static let kernelDropped: UInt32 = 0x0000_0004
    private static let eventIDsWrapped: UInt32 = 0x0000_0008
    private static let historyDone: UInt32 = 0x0000_0010
    private static let rootChanged: UInt32 = 0x0000_0020

    public static var currentEventID: UInt64 { FSEventsGetCurrentEventId() }

    public static func volumeUUID(device: Int32) -> String? {
        guard let uuid = FSEventsCopyUUIDForDevice(dev_t(device)) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    struct RawEvent {
        let path: String
        let flags: UInt32
    }

    private final class Collector {
        var events: [RawEvent] = []
        let done = DispatchSemaphore(value: 0)
    }

    /// 先合并同路径的标志，再按组件去掉递归扫描已覆盖的子项。
    /// 丢失信号即使没有路径、落在订阅范围的上级，或者与 HistoryDone 同批，也不能忽略。
    static func reduce(_ events: [RawEvent], under paths: [String]) -> Result {
        var flagsByPath = [String: UInt32]()
        var full = false
        var count = 0
        let recursiveMask = mustScanSubDirs | userDropped | kernelDropped
        for event in events {
            let flags = event.flags
            if flags & (eventIDsWrapped | rootChanged) != 0 { full = true }
            if flags & historyDone != 0 && flags & recursiveMask == 0 { continue }
            count += 1
            guard event.path.hasPrefix("/") else { full = true; continue }
            let path = PathUtil.normalize(event.path)
            if flags & recursiveMask != 0 && !paths.contains(where: { PathUtil.isAncestor($0, of: path) }) {
                full = true
            }
            flagsByPath[path, default: 0] |= flags
        }
        let recursive = Set(flagsByPath.compactMap { $0.value & recursiveMask == 0 ? nil : $0.key })
        let changes = flagsByPath.compactMap { path, flags -> Change? in
            guard !covered(path, by: recursive, includingSelf: false) else { return nil }
            return Change(path: path, recursive: recursive.contains(path), dropped: flags & (userDropped | kernelDropped) != 0)
        }
        return Result(changes: changes, requiresFullRescan: full, eventCount: count)
    }

    static func covered(_ path: String, by roots: Set<String>, includingSelf: Bool = true) -> Bool {
        guard !roots.isEmpty else { return false }
        if includingSelf && roots.contains(path) { return true }
        var p = path
        while p != "/" {
            let parent = PathUtil.parent(p)
            if parent == p || parent.isEmpty { return false }
            if roots.contains(parent) { return true }
            p = parent
        }
        return false
    }

    /// `received` 在等待期间约每 0.5 秒回报一次已收到的事件数（变更多时这一步可能要几十秒）。
    public static func changes(
        since eventID: UInt64, under paths: [String], timeout: TimeInterval = 180, received: ((Int) -> Void)? = nil
    ) -> Result? {
        let collector = Collector()
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(collector).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let collector = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self)
            var finished = false
            for index in 0..<count {
                let flags = eventFlags[index]
                collector.events.append(RawEvent(path: paths[index] as? String ?? "", flags: flags))
                if flags & FSEventsHistory.historyDone != 0 { finished = true }
            }
            if finished { collector.done.signal() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(eventID),
            0,
            flags
        ) else { return nil }

        let queue = DispatchQueue(label: "msm.fsevents.history")
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        var finished = false
        while !finished, Date() < deadline {
            finished = collector.done.wait(timeout: .now() + min(0.5, max(0.01, deadline.timeIntervalSinceNow))) == .success
            if !finished, let received { received(queue.sync { collector.events.count }) }
        }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        // 超时也要等正在执行的回调退出，其 context 使用了 passUnretained。
        let events = queue.sync { collector.events }
        guard finished else { return nil }
        return reduce(events, under: paths)
    }
}
