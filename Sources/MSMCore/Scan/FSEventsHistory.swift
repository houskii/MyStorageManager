import CoreServices
import Foundation

/// 回放 FSEvents 历史：macOS 为每个卷持久记录目录级变更，
/// 拿上次扫描时的事件 ID 就能知道之后哪些目录变过，只重读这些目录。
public enum FSEventsHistory {
    public struct Change: Hashable, Sendable {
        public var path: String
        /// 事件被合并或丢失，需要递归重扫该目录。
        public var recursive: Bool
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

    private final class Collector {
        var changes: [String: Bool] = [:]
        var requiresFull = false
        var count = 0
        let done = DispatchSemaphore(value: 0)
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
            for index in 0..<count {
                let flags = eventFlags[index]
                if flags & FSEventsHistory.historyDone != 0 {
                    collector.done.signal()
                    continue
                }
                if flags & (FSEventsHistory.eventIDsWrapped | FSEventsHistory.rootChanged) != 0 {
                    collector.requiresFull = true
                }
                guard let raw = paths[index] as? String else { continue }
                let recursive = flags & (FSEventsHistory.mustScanSubDirs | FSEventsHistory.userDropped | FSEventsHistory.kernelDropped) != 0
                let path = PathUtil.normalize(raw)
                collector.changes[path] = (collector.changes[path] ?? false) || recursive
                collector.count += 1
            }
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
            if !finished, let received { received(queue.sync { collector.count }) }
        }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        guard finished else { return nil }
        return queue.sync {
            Result(
                changes: collector.changes.map { Change(path: $0.key, recursive: $0.value) },
                requiresFullRescan: collector.requiresFull,
                eventCount: collector.count
            )
        }
    }
}
