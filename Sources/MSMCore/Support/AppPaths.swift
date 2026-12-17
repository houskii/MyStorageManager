import Foundation

/// 本机数据目录。可用环境变量 MSM_HOME 覆盖，方便测试和隔离。
public struct AppPaths: Sendable {
    public let root: String

    public init(root: String? = nil) {
        if let root {
            self.root = PathUtil.normalize(root)
        } else if let override = ProcessInfo.processInfo.environment["MSM_HOME"], !override.isEmpty {
            self.root = PathUtil.normalize(override)
        } else {
            self.root = PathUtil.home + "/Library/Application Support/MyStorageManager"
        }
    }

    public var database: String { root + "/msm.sqlite" }
    public var config: String { root + "/config.json" }
    public var runManifests: String { root + "/runs" }
    public var gitBackups: String { root + "/git-backups" }
    public var aiAnalyses: String { root + "/ai-analyses.json" }
    /// AI 命令行后端的工作目录，保持为空，避免它把当前目录当成项目。
    public var aiWorkDirectory: String { root + "/ai-work" }

    public func ensureExists() throws {
        for directory in [root, runManifests, gitBackups, aiWorkDirectory] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
    }
}
