import Foundation
import MSMCore

struct Arguments {
    var positional: [String] = []
    var flags: Set<String> = []
    var options: [String: [String]] = [:]

    static let valued: Set<String> = ["--root", "--from", "--to", "--days", "--depth", "--top", "--rule", "--path", "--id", "--limit"]

    init(_ raw: [String]) {
        var index = 0
        while index < raw.count {
            let item = raw[index]
            if item.hasPrefix("--") {
                if let equals = item.firstIndex(of: "=") {
                    options[String(item[..<equals]), default: []].append(String(item[item.index(after: equals)...]))
                } else if Self.valued.contains(item), index + 1 < raw.count {
                    options[item, default: []].append(raw[index + 1])
                    index += 1
                } else {
                    flags.insert(item)
                }
            } else {
                positional.append(item)
            }
            index += 1
        }
    }

    func has(_ flag: String) -> Bool { flags.contains(flag) }
    func value(_ name: String) -> String? { options[name]?.last }
    func values(_ name: String) -> [String] { options[name] ?? [] }
    func int(_ name: String) -> Int? { value(name).flatMap(Int.init) }
    var json: Bool { has("--json") }
}

enum Out {
    static func line(_ text: String = "") { print(text) }

    static func error(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    static func status(_ text: String) {
        guard isatty(STDERR_FILENO) == 1 else { return }
        FileHandle.standardError.write(Data(("\r\u{1B}[2K" + text).utf8))
    }

    static func clearStatus() {
        guard isatty(STDERR_FILENO) == 1 else { return }
        FileHandle.standardError.write(Data("\r\u{1B}[2K".utf8))
    }

    static func json<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }

    /// 终端显示宽度：中日韩字符按 2 列算。
    static func width(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { total, scalar in
            let value = scalar.value
            let wide = (0x1100...0x115F).contains(value) || (0x2E80...0xA4CF).contains(value) || (0xAC00...0xD7A3).contains(value)
                || (0xF900...0xFAFF).contains(value) || (0xFE30...0xFE4F).contains(value) || (0xFF00...0xFF60).contains(value)
                || (0xFFE0...0xFFE6).contains(value) || (0x1F300...0x1FAFF).contains(value)
            return total + (wide ? 2 : 1)
        }
    }

    static func pad(_ text: String, _ size: Int, right: Bool = false) -> String {
        let padding = String(repeating: " ", count: max(0, size - width(text)))
        return right ? padding + text : text + padding
    }

    static func bar(_ part: Int64, of whole: Int64, width: Int = 20) -> String {
        guard whole > 0 else { return String(repeating: " ", count: width) }
        let filled = Int((Double(part) / Double(whole) * Double(width)).rounded())
        return String(repeating: "█", count: min(width, filled)) + String(repeating: "·", count: max(0, width - filled))
    }

    static func confirm(_ question: String, assumeYes: Bool) -> Bool {
        if assumeYes { return true }
        guard isatty(STDIN_FILENO) == 1 else {
            error("需要确认，但当前不是交互终端；如确认执行请加 --yes")
            return false
        }
        print(question + " [y/N] ", terminator: "")
        let answer = readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
        return answer == "y" || answer == "yes"
    }
}
