import Foundation

/// MSM_DEBUG=1 时把慢操作打到 stderr，用于定位扫描瓶颈。
enum Debug {
    static let enabled = ProcessInfo.processInfo.environment["MSM_DEBUG"] == "1"

    static func slow(_ label: String, _ detail: String, since start: Date, threshold: TimeInterval = 0.3) {
        guard enabled else { return }
        let elapsed = Date().timeIntervalSince(start)
        guard elapsed >= threshold else { return }
        FileHandle.standardError.write(Data("\n[慢] \(label) \(Format.duration(elapsed)) \(detail)\n".utf8))
    }

    static func log(_ message: String) {
        guard enabled else { return }
        FileHandle.standardError.write(Data("\n[debug] \(message)\n".utf8))
    }
}
