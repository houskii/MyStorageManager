import Foundation

/// 模型的回答不保证是纯 JSON：可能带说明文字、Markdown 围栏或多余的大括号。
public enum AIResponseParser {
    public static func parse(_ raw: String) throws -> AIReply {
        let text = stripFences(raw)
        let candidates = balancedObjects(in: text)
        var firstVerdictError: Error?
        for candidate in candidates {
            guard let object = try? JSONSerialization.jsonObject(with: Data(candidate.utf8)) as? [String: Any],
                  object["verdict"] != nil else { continue }
            do {
                return try JSONDecoder().decode(AIReply.self, from: Data(candidate.utf8))
            } catch {
                if firstVerdictError == nil { firstVerdictError = error }
            }
        }
        let preview = String(raw.prefix(300))
        if let firstVerdictError {
            throw MSMError("无法解析 AI 回复：\(firstVerdictError.localizedDescription)\n原文前 300 字：\(preview)")
        }
        throw MSMError("AI 回复里没有找到包含 verdict 的 JSON 对象\n原文前 300 字：\(preview)")
    }

    /// 去掉 ``` 和 ```json 围栏；后续扫描会忽略围栏之外的其他文字。
    static func stripFences(_ raw: String) -> String {
        raw.replacingOccurrences(of: "```json", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "```JSON", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "```", with: "")
    }

    /// 找到文本里所有平衡的 {…}，正确处理字符串中的大括号和转义引号。
    static func balancedObjects(in text: String) -> [String] {
        var result: [(offset: Int, text: String)] = []
        var stack: [(start: String.Index, offset: Int)] = []
        var inString = false
        var escaped = false
        for (offset, index) in text.indices.enumerated() {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
                continue
            }
            switch character {
            case "\"":
                if !stack.isEmpty { inString = true }
            case "{":
                stack.append((index, offset))
            case "}":
                guard let begin = stack.popLast() else { continue }
                result.append((begin.offset, String(text[begin.start...index])))
            default:
                break
            }
        }
        return result.sorted { $0.offset < $1.offset }.map { $0.text }
    }
}
