import Foundation

/// AI 分析结果，按路径只保留最新一条，存在 ai-analyses.json。
public final class AIAnalysisStore: @unchecked Sendable {
    private let path: String
    private let state: Locked<[String: AIAnalysisResult]>

    public init(paths: AppPaths) {
        path = paths.aiAnalyses
        var loaded: [String: AIAnalysisResult] = [:]
        if let data = FileManager.default.contents(atPath: paths.aiAnalyses) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let results = try? decoder.decode([AIAnalysisResult].self, from: data) {
                loaded = Dictionary(results.map { ($0.path, $0) }, uniquingKeysWith: { a, b in
                    a.analyzedAt >= b.analyzedAt ? a : b
                })
            }
        }
        state = Locked(loaded)
    }

    public func all() -> [AIAnalysisResult] {
        state.withValue { values in
            values.values.sorted { $0.analyzedAt > $1.analyzedAt }
        }
    }

    public func result(for path: String) -> AIAnalysisResult? {
        state.withValue { $0[PathUtil.normalize(path)] }
    }

    public func save(_ result: AIAnalysisResult) {
        var result = result
        result.path = PathUtil.normalize(result.path)
        state.withValue { values in
            if let existing = values[result.path], existing.analyzedAt > result.analyzedAt { return }
            values[result.path] = result
            write(values)
        }
    }

    public func remove(path: String) {
        state.withValue { values in
            values.removeValue(forKey: PathUtil.normalize(path))
            write(values)
        }
    }

    private func write(_ values: [String: AIAnalysisResult]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(values.values.sorted { $0.analyzedAt > $1.analyzedAt }) else { return }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
