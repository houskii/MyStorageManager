import Foundation

/// 一次预览的临时状态，不参与 AppConfig 持久化，也不从风险级别推断勾选。
public struct CleanupSelection {
    public private(set) var checked = Set<String>()
    public private(set) var whole = Set<String>()

    public init() {}

    public mutating func setChecked(_ value: Bool, folder: CleanupFolder) {
        if value {
            checked.insert(folder.id)
        } else {
            checked.remove(folder.id)
            whole.remove(folder.id)
        }
    }

    public mutating func setWhole(_ value: Bool, folder: CleanupFolder) {
        if value && folder.allowWhole { whole.insert(folder.id) } else { whole.remove(folder.id) }
    }

    public func useWhole(_ folder: CleanupFolder) -> Bool {
        folder.allowWhole && (folder.partialPaths.isEmpty || whole.contains(folder.id))
    }

    public func selected(from folders: [CleanupFolder]) -> [(folder: CleanupFolder, whole: Bool)] {
        folders.filter { checked.contains($0.id) }.map { ($0, useWhole($0)) }
    }
}
