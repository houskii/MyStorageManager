import Foundation

/// 版本号比较：数字段按数值比较，核心版本相同时正式版高于带后缀的预发布版。
/// 例：2.1.21 > 2.1.21-eap-10108 > 2.1.21-eap-10035 > 2.0.255-bytekmp.beta.6
public enum VersionOrder {
    enum Token: Equatable {
        case number(Int)
        case text(String)
    }

    static func tokenize(_ value: String) -> [Token] {
        var tokens: [Token] = []
        var buffer = ""
        var bufferIsDigit = false
        func flush() {
            guard !buffer.isEmpty else { return }
            if bufferIsDigit, let number = Int(buffer.prefix(18)) {
                tokens.append(.number(number))
            } else {
                tokens.append(.text(buffer.lowercased()))
            }
            buffer = ""
        }
        for character in value {
            if character.isNumber {
                if !bufferIsDigit { flush() }
                bufferIsDigit = true
                buffer.append(character)
            } else if character.isLetter {
                if bufferIsDigit { flush() }
                bufferIsDigit = false
                buffer.append(character)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }

    /// 拆成核心版本（开头的数字和点）和后缀。
    static func split(_ value: String) -> (core: [Int], suffix: String) {
        var core: [Int] = []
        var index = value.startIndex
        var digits = ""
        while index < value.endIndex {
            let character = value[index]
            if character.isNumber {
                digits.append(character)
            } else if character == ".", !digits.isEmpty {
                core.append(Int(digits.prefix(18)) ?? 0)
                digits = ""
            } else {
                break
            }
            index = value.index(after: index)
        }
        if !digits.isEmpty { core.append(Int(digits.prefix(18)) ?? 0) }
        let suffix = String(value[index...]).trimmingCharacters(in: CharacterSet(charactersIn: "-_.+ "))
        return (core, suffix)
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = split(lhs)
        let right = split(rhs)
        if !left.core.isEmpty || !right.core.isEmpty {
            let count = max(left.core.count, right.core.count)
            for i in 0..<count {
                let a = i < left.core.count ? left.core[i] : 0
                let b = i < right.core.count ? right.core[i] : 0
                if a != b { return a < b ? .orderedAscending : .orderedDescending }
            }
            if left.suffix.isEmpty != right.suffix.isEmpty {
                return left.suffix.isEmpty ? .orderedDescending : .orderedAscending
            }
            return compareTokens(tokenize(left.suffix), tokenize(right.suffix))
        }
        return compareTokens(tokenize(lhs), tokenize(rhs))
    }

    static func compareTokens(_ lhs: [Token], _ rhs: [Token]) -> ComparisonResult {
        for (a, b) in zip(lhs, rhs) {
            switch (a, b) {
            case let (.number(x), .number(y)) where x != y:
                return x < y ? .orderedAscending : .orderedDescending
            case let (.text(x), .text(y)) where x != y:
                return x < y ? .orderedAscending : .orderedDescending
            case (.number, .text):
                return .orderedDescending
            case (.text, .number):
                return .orderedAscending
            default:
                continue
            }
        }
        if lhs.count == rhs.count { return .orderedSame }
        return lhs.count < rhs.count ? .orderedAscending : .orderedDescending
    }

    public static func isNewer(_ lhs: String, than rhs: String) -> Bool {
        compare(lhs, rhs) == .orderedDescending
    }
}
