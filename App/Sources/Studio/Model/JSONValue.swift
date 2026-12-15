// Ordered JSON AST with exact line/column parsing and deterministic 2-space pretty printing.
// Used by Plugin Studio to preserve unknown forward-compatible keys, key order, and numeric precision
// across Visual <-> JSON round-trips.
import Foundation

enum JSONValue: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([(String, JSONValue)])

    static func == (lhs: JSONValue, rhs: JSONValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.double(let a), .double(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            return zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default: return false
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let v): return Int(exactly: v)
        case .double(let v): return Int(exactly: v)
        default: return nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case .int(let v): return v
        case .double(let v): return Int64(exactly: v)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .int(let v): return Double(v)
        case .double(let v): return v
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    var arrayValue: [JSONValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    var objectEntries: [(String, JSONValue)]? {
        if case .object(let v) = self { return v }
        return nil
    }

    static func number(_ value: Double) -> JSONValue {
        if let intVal = Int64(exactly: value), abs(value) <= 9_007_199_254_740_991.0 {
            return .int(intVal)
        }
        return .double(value)
    }

    // Shortest lossless IEEE-754 decimal representation (POSIX, never truncates precision like %.12g or %g).
    static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if let intVal = Int64(exactly: value), abs(value) < 1e15 {
            return String(intVal)
        }
        return String(value)
    }

    // MARK: - Parser

    struct ParseError: Error, Equatable {
        let message: String
        let line: Int
        let column: Int
    }

    static func parse(_ text: String) throws -> JSONValue {
        var parser = JSONParser(text)
        let value = try parser.parseValue()
        parser.skipWhitespace()
        if !parser.isAtEnd {
            throw parser.makeError("Unexpected trailing character")
        }
        return value
    }

    // MARK: - Pretty Printer

    func prettyPrinted(indentStep: Int = 2) -> String {
        var out = ""
        write(into: &out, indent: 0, step: indentStep)
        return out
    }

    private func write(into out: inout String, indent: Int, step: Int) {
        switch self {
        case .null:
            out.append("null")
        case .bool(let value):
            out.append(value ? "true" : "false")
        case .int(let value):
            out.append(String(value))
        case .double(let value):
            out.append(Self.formatNumber(value))
        case .string(let value):
            Self.writeEscapedString(value, into: &out)
        case .array(let items):
            if items.isEmpty {
                out.append("[]")
                return
            }
            if Self.shouldInlineArray(items) {
                out.append("[")
                for (i, item) in items.enumerated() {
                    if i > 0 { out.append(", ") }
                    item.write(into: &out, indent: indent, step: step)
                }
                out.append("]")
                return
            }
            out.append("[\n")
            let childIndent = indent + step
            let pad = String(repeating: " ", count: childIndent)
            for (i, item) in items.enumerated() {
                out.append(pad)
                item.write(into: &out, indent: childIndent, step: step)
                if i + 1 < items.count { out.append(",") }
                out.append("\n")
            }
            out.append(String(repeating: " ", count: indent))
            out.append("]")
        case .object(let pairs):
            if pairs.isEmpty {
                out.append("{}")
                return
            }
            if Self.shouldInlineObject(pairs) {
                out.append("{ ")
                for (i, (key, value)) in pairs.enumerated() {
                    if i > 0 { out.append(", ") }
                    Self.writeEscapedString(key, into: &out)
                    out.append(": ")
                    value.write(into: &out, indent: indent, step: step)
                }
                out.append(" }")
                return
            }
            out.append("{\n")
            let childIndent = indent + step
            let pad = String(repeating: " ", count: childIndent)
            for (i, (key, value)) in pairs.enumerated() {
                out.append(pad)
                Self.writeEscapedString(key, into: &out)
                out.append(": ")
                value.write(into: &out, indent: childIndent, step: step)
                if i + 1 < pairs.count { out.append(",") }
                out.append("\n")
            }
            out.append(String(repeating: " ", count: indent))
            out.append("}")
        }
    }

    private static func isScalar(_ value: JSONValue) -> Bool {
        switch value {
        case .null, .bool, .int, .double, .string: return true
        case .array, .object: return false
        }
    }

    private static func shouldInlineArray(_ items: [JSONValue]) -> Bool {
        guard items.allSatisfy(isScalar) else { return false }
        let estimated = items.reduce(2) { acc, item in
            switch item {
            case .string(let s): return acc + s.count + 4
            default: return acc + 8
            }
        }
        return estimated <= 96
    }

    private static func shouldInlineObject(_ pairs: [(String, JSONValue)]) -> Bool {
        guard pairs.count <= 3, pairs.allSatisfy({ isScalar($0.1) }) else { return false }
        let estimated = pairs.reduce(4) { acc, pair in
            let valLen: Int
            if case .string(let s) = pair.1 { valLen = s.count + 2 } else { valLen = 6 }
            return acc + pair.0.count + valLen + 6
        }
        return estimated <= 88
    }

    private static func writeEscapedString(_ value: String, into out: inout String) {
        out.append("\"")
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out.append("\\\"")
            case "\\": out.append("\\\\")
            case "\u{08}": out.append("\\b")
            case "\u{0C}": out.append("\\f")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            default:
                if scalar.value < 0x20 {
                    out.append(String(format: "\\u%04x", scalar.value))
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out.append("\"")
    }
}

private struct JSONParser {
    private let scalars: [UnicodeScalar]
    private var index = 0
    private var line = 1
    private var column = 1

    init(_ text: String) {
        var list = Array(text.unicodeScalars)
        // Strip UTF-8 BOM if present
        if list.first == "\u{FEFF}" {
            list.removeFirst()
        }
        self.scalars = list
    }

    var isAtEnd: Bool { index >= scalars.count }

    private var current: UnicodeScalar? {
        index < scalars.count ? scalars[index] : nil
    }

    func makeError(_ message: String) -> JSONValue.ParseError {
        JSONValue.ParseError(message: message, line: line, column: column)
    }

    private mutating func advance() -> UnicodeScalar? {
        guard index < scalars.count else { return nil }
        let ch = scalars[index]
        index += 1
        if ch == "\n" {
            line += 1
            column = 1
        } else {
            column += 1
        }
        return ch
    }

    mutating func skipWhitespace() {
        while let ch = current {
            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" {
                _ = advance()
            } else {
                break
            }
        }
    }

    mutating func parseValue() throws -> JSONValue {
        skipWhitespace()
        guard let ch = current else {
            throw makeError("Unexpected end of JSON input")
        }
        switch ch {
        case "{": return try parseObject()
        case "[": return try parseArray()
        case "\"": return .string(try parseString())
        case "t": return try parseLiteral("true", value: .bool(true))
        case "f": return try parseLiteral("false", value: .bool(false))
        case "n": return try parseLiteral("null", value: .null)
        case "-", "0"..."9": return try parseNumber()
        default:
            throw makeError("Unexpected character '\(ch)'")
        }
    }

    private mutating func parseLiteral(_ expected: String, value: JSONValue) throws -> JSONValue {
        for expectedScalar in expected.unicodeScalars {
            guard current == expectedScalar else {
                throw makeError("Expected '\(expected)'")
            }
            _ = advance()
        }
        return value
    }

    private mutating func parseObject() throws -> JSONValue {
        _ = advance() // '{'
        skipWhitespace()
        var pairs: [(String, JSONValue)] = []
        if current == "}" {
            _ = advance()
            return .object(pairs)
        }
        while true {
            skipWhitespace()
            guard current == "\"" else {
                throw makeError("Expected string key in object")
            }
            let key = try parseString()
            skipWhitespace()
            guard current == ":" else {
                throw makeError("Expected ':' after object key")
            }
            _ = advance()
            let value = try parseValue()
            // Preserve last value on duplicate key, matching NSJSONSerialization
            if let existing = pairs.firstIndex(where: { $0.0 == key }) {
                pairs[existing] = (key, value)
            } else {
                pairs.append((key, value))
            }
            skipWhitespace()
            if current == "," {
                _ = advance()
                continue
            }
            if current == "}" {
                _ = advance()
                return .object(pairs)
            }
            throw makeError("Expected ',' or '}' in object")
        }
    }

    private mutating func parseArray() throws -> JSONValue {
        _ = advance() // '['
        skipWhitespace()
        var items: [JSONValue] = []
        if current == "]" {
            _ = advance()
            return .array(items)
        }
        while true {
            let value = try parseValue()
            items.append(value)
            skipWhitespace()
            if current == "," {
                _ = advance()
                continue
            }
            if current == "]" {
                _ = advance()
                return .array(items)
            }
            throw makeError("Expected ',' or ']' in array")
        }
    }

    private mutating func parseString() throws -> String {
        _ = advance() // opening '"'
        var out = ""
        while let ch = advance() {
            if ch == "\"" {
                return out
            }
            if ch.value < 0x20 {
                throw makeError("Unescaped control character in string")
            }
            if ch == "\\" {
                guard let esc = advance() else {
                    throw makeError("Unterminated escape sequence in string")
                }
                switch esc {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "/": out.append("/")
                case "b": out.append("\u{08}")
                case "f": out.append("\u{0C}")
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "u":
                    let first = try parseHex4()
                    if first >= 0xD800 && first <= 0xDBFF {
                        guard advance() == "\\", advance() == "u" else {
                            throw makeError("Expected low surrogate pair after \\u escape")
                        }
                        let second = try parseHex4()
                        guard second >= 0xDC00 && second <= 0xDFFF else {
                            throw makeError("Invalid low surrogate in \\u escape")
                        }
                        let combined = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                        guard let scalar = UnicodeScalar(combined) else {
                            throw makeError("Invalid Unicode scalar")
                        }
                        out.unicodeScalars.append(scalar)
                    } else if let scalar = UnicodeScalar(first) {
                        out.unicodeScalars.append(scalar)
                    } else {
                        throw makeError("Invalid Unicode scalar in \\u escape")
                    }
                default:
                    throw makeError("Invalid escape character '\\\(esc)'")
                }
            } else {
                out.unicodeScalars.append(ch)
            }
        }
        throw makeError("Unterminated string literal")
    }

    private mutating func parseHex4() throws -> UInt32 {
        var result: UInt32 = 0
        for _ in 0..<4 {
            guard let ch = advance() else {
                throw makeError("Incomplete \\u escape sequence")
            }
            let v: UInt32
            switch ch.value {
            case 0x30...0x39: v = ch.value - 0x30
            case 0x41...0x46: v = ch.value - 0x41 + 10
            case 0x61...0x66: v = ch.value - 0x61 + 10
            default:
                throw makeError("Invalid hex digit in \\u escape")
            }
            result = (result << 4) | v
        }
        return result
    }

    private mutating func parseNumber() throws -> JSONValue {
        let start = index
        var isFloat = false
        if current == "-" { _ = advance() }
        guard let first = current, first >= "0", first <= "9" else {
            throw makeError("Expected digit in number")
        }
        if first == "0" {
            _ = advance()
            if let next = current, next >= "0", next <= "9" {
                throw makeError("Leading zeros are not allowed in JSON numbers")
            }
        } else {
            while let ch = current, ch >= "0", ch <= "9" { _ = advance() }
        }
        if current == "." {
            isFloat = true
            _ = advance()
            guard let frac = current, frac >= "0", frac <= "9" else {
                throw makeError("Expected digit after decimal point")
            }
            while let ch = current, ch >= "0", ch <= "9" { _ = advance() }
        }
        if current == "e" || current == "E" {
            isFloat = true
            _ = advance()
            if current == "+" || current == "-" { _ = advance() }
            guard let exp = current, exp >= "0", exp <= "9" else {
                throw makeError("Expected digit in exponent")
            }
            while let ch = current, ch >= "0", ch <= "9" { _ = advance() }
        }
        let text = String(String.UnicodeScalarView(scalars[start..<index]))
        if !isFloat, let intVal = Int64(text) {
            return .int(intVal)
        }
        guard let doubleVal = Double(text), doubleVal.isFinite else {
            throw makeError("Invalid number '\(text)'")
        }
        return .double(doubleVal)
    }
}
