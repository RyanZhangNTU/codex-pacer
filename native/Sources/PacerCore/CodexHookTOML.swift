import Foundation

/// A forward-only cursor. Containers and multiline strings consume their own delimiters
/// so that only the document parser can start a table.
struct CodexHookTOML {
    enum Value {
        case text(String), flag(Bool), other

        func boolean() throws -> Bool {
            guard case .flag(let value) = self else { throw CodexHookUncertainty.unsupportedConfig }
            return value
        }
        func string() throws -> String {
            guard case .text(let value) = self else { throw CodexHookUncertainty.unsupportedConfig }
            return value
        }
        func nonemptyString() throws -> String {
            let value = try string()
            guard !value.isEmpty else { throw CodexHookUncertainty.unsupportedConfig }
            return value
        }
    }

    private var rest: Substring.UnicodeScalarView
    private let invalid = CodexHookUncertainty.unsupportedConfig
    init(_ text: String) { rest = text[...].unicodeScalars }
    var position: String.Index { rest.startIndex }
    var atEnd: Bool { rest.isEmpty }

    mutating func take(_ scalar: Unicode.Scalar) -> Bool {
        guard rest.first == scalar else { return false }
        rest.removeFirst()
        return true
    }

    mutating func require(_ scalar: Unicode.Scalar) throws {
        guard take(scalar) else { throw invalid }
    }

    mutating func spaces() {
        rest = rest.drop(while: { $0 == " " || $0 == "\t" })
    }

    private mutating func newline() throws -> Bool {
        if take("\r") { try require("\n"); return true }
        return take("\n")
    }

    private func printable(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\t" || (scalar.value >= 32 && scalar.value != 127)
    }

    private mutating func comment() throws {
        guard take("#") else { return }
        while let c = rest.first, c != "\r", c != "\n" {
            guard printable(c) else { throw invalid }
            rest.removeFirst()
        }
    }

    mutating func endStatement() throws {
        spaces()
        try comment()
        if !atEnd { guard try newline() else { throw invalid } }
    }

    mutating func skipLayout() throws {
        repeat {
            spaces()
            try comment()
        } while try newline()
    }

    mutating func keyPath() throws -> [String] {
        var keys: [String] = []
        repeat {
            spaces()
            guard keys.count < 64, let c = rest.first else { throw invalid }
            if c == "\"" || c == "'" {
                rest.removeFirst()
                keys.append(try stringBody(quote: c, multiline: false))
            } else {
                let key = rest.prefix { ("a"..."z").contains($0) || ("A"..."Z").contains($0) ||
                    ("0"..."9").contains($0) || $0 == "_" || $0 == "-" }
                guard !key.isEmpty else { throw invalid }
                keys.append(String(key))
                rest = rest[key.endIndex...]
            }
            spaces()
        } while take(".")
        return keys
    }

    mutating func value(depth: Int = 0) throws -> Value {
        guard depth < 64, let c = rest.first else { throw invalid }
        switch c {
        case "\"", "'":
            rest.removeFirst()
            let multiline = rest.prefix(2).elementsEqual([c, c])
            if multiline { rest.removeFirst(2) }
            let string = try stringBody(quote: c, multiline: multiline)
            return multiline ? .other : .text(string)
        case "[":
            rest.removeFirst()
            try skipLayout()
            while !take("]") {
                _ = try value(depth: depth + 1)
                try skipLayout()
                if take("]") { break }
                try require(",")
                try skipLayout()
            }
            return .other
        case "{":
            rest.removeFirst()
            try skipLayout()
            while !take("}") {
                _ = try keyPath()
                try require("=")
                spaces()
                _ = try value(depth: depth + 1)
                try skipLayout()
                if take("}") { break }
                try require(",")
                try skipLayout()
            }
            return .other
        default:
            return try bareValue()
        }
    }

    // Only booleans enter the projection. These other scalar forms delimit unrelated values.
    private static let integer = #"(?:[+-]?(?:0|[1-9](?:_?[0-9])*)|0x[0-9A-Fa-f](?:_?[0-9A-Fa-f])*|0o[0-7](?:_?[0-7])*|0b[01](?:_?[01])*)"#
    private static let float = #"[+-]?(?:(?:0|[1-9](?:_?[0-9])*)(?:\.[0-9](?:_?[0-9])*)?(?:[eE][+-]?[0-9](?:_?[0-9])*)?|inf|nan)"#
    private static let date = #"[0-9]{4}-[0-9]{2}-[0-9]{2}"#
    private static let time = #"[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?"#
    private static let scalar = try! NSRegularExpression(pattern:
        "^(?:\(integer)|\(float)|\(date)(?:[Tt ]\(time)(?:[Zz]|[+-][0-9]{2}:[0-9]{2})?)?|\(time))$")

    private mutating func bareToken() -> String {
        let token = rest.prefix { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".:+-_".unicodeScalars.contains($0)) }
        rest = rest[token.endIndex...]
        return String(token)
    }

    private mutating func bareValue() throws -> Value {
        var token = bareToken()
        if token == "true" { return .flag(true) }
        if token == "false" { return .flag(false) }
        // TOML also permits a single space between a local date and time.
        if token.utf8.count == 10, token.contains("-"), rest.first == " ",
           let next = rest.dropFirst().first, ("0"..."9").contains(next) {
            rest.removeFirst()
            token += " " + bareToken()
        }
        let range = NSRange(location: 0, length: token.utf8.count)
        guard (1...256).contains(range.length), Self.scalar.firstMatch(in: token, options: [], range: range) != nil else { throw invalid }
        return .other
    }

    private mutating func stringBody(quote: Unicode.Scalar, multiline: Bool) throws -> String {
        var result = ""
        if multiline { _ = try newline() }
        while let c = rest.first {
            if c == quote {
                rest.removeFirst()
                if !multiline { return result }
                var count = 1
                while count < 5 && take(quote) { count += 1 }
                for _ in 0..<(count >= 3 ? count - 3 : count) { result.unicodeScalars.append(quote) }
                if count >= 3 { return result }
            } else if c == "\r" || c == "\n" {
                guard multiline, try newline() else { throw invalid }
                result.append("\n")
            } else if c == "\\", quote == "\"" {
                rest.removeFirst()
                if multiline, rest.first == " " || rest.first == "\t" || rest.first == "\r" || rest.first == "\n" {
                    spaces()
                    guard try newline() else { throw invalid }
                    repeat { spaces() } while try newline()
                } else {
                    result.unicodeScalars.append(try escape())
                }
            } else {
                guard printable(c) else { throw invalid }
                result.unicodeScalars.append(c)
                rest.removeFirst()
            }
        }
        throw invalid
    }

    private mutating func escape() throws -> Unicode.Scalar {
        guard let c = rest.popFirst() else { throw invalid }
        switch c {
        case "\"", "\\": return c
        case "b": return "\u{8}"
        case "t": return "\t"
        case "n": return "\n"
        case "f": return "\u{c}"
        case "r": return "\r"
        case "u", "U":
            let count = c == "u" ? 4 : 8
            let digits = rest.prefix(count)
            guard digits.count == count, digits.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }),
                  let number = UInt32(String(digits), radix: 16), let value = Unicode.Scalar(number) else { throw invalid }
            rest = rest[digits.endIndex...]
            return value
        default: throw invalid
        }
    }
}
