import Foundation

/// 版本引用索引：读取本机各 git 仓库根目录下的少量配置文件（gradle.properties、
/// gradle-wrapper.properties、.nvmrc 等），用来判断某个工具链版本是否仍被项目使用。
public struct ReferenceIndex: Sendable {
    public struct Document: Sendable {
        public var repo: String
        public var file: String
        public var content: String
    }

    public private(set) var documents: [Document] = []
    public private(set) var repositoryCount = 0

    public init() {}

    public static func build(repositories: [String], files: Set<String>) -> ReferenceIndex {
        var index = ReferenceIndex()
        index.repositoryCount = repositories.count
        let globalFiles = ["~/.gradle/gradle.properties"]
        for file in globalFiles {
            let path = PathUtil.normalize(file)
            if let content = read(path) {
                index.documents.append(Document(repo: PathUtil.parent(path), file: path, content: content))
            }
        }
        let collected = Locked([Document]())
        let repos = Array(Set(repositories))
        DispatchQueue.concurrentPerform(iterations: repos.count) { i in
            let repo = repos[i]
            var local: [Document] = []
            for file in files {
                let path = PathUtil.join(repo, file)
                if let content = read(path) { local.append(Document(repo: repo, file: path, content: content)) }
            }
            if !local.isEmpty { collected.withValue { $0.append(contentsOf: local) } }
        }
        index.documents.append(contentsOf: collected.withValue { $0 })
        return index
    }

    private static func read(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 512 * 1024) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// 引用了 token 的仓库路径（去重）。
    public func repositories(referencing token: String) -> [String] {
        guard !token.isEmpty else { return [] }
        var result: [String] = []
        for document in documents where Self.contains(document.content, token: token) {
            if !result.contains(document.repo) { result.append(document.repo) }
        }
        return result
    }

    /// 带边界的包含判断：避免 8.1 命中 8.14、2.1.21-eap-1003 命中 2.1.21-eap-10035。
    static func contains(_ content: String, token: String) -> Bool {
        var searchRange = content.startIndex..<content.endIndex
        while let range = content.range(of: token, options: .literal, range: searchRange) {
            let beforeOK: Bool = {
                guard range.lowerBound > content.startIndex else { return true }
                let character = content[content.index(before: range.lowerBound)]
                return !(character.isLetter || character.isNumber || character == ".")
            }()
            let afterOK: Bool = {
                guard range.upperBound < content.endIndex else { return true }
                let character = content[range.upperBound]
                if character.isLetter || character.isNumber { return false }
                if character == "." {
                    let next = content.index(after: range.upperBound)
                    if next < content.endIndex, content[next].isNumber { return false }
                }
                return true
            }()
            if beforeOK, afterOK { return true }
            searchRange = range.upperBound..<content.endIndex
        }
        return false
    }
}
