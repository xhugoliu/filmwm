import Foundation

/// A lightweight, zero-dependency TOML subset value tree.
public enum TOMLValue: Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([TOMLValue])
    case table([String: TOMLValue])

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        if case .int(let v) = self { return v }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let v): return v
        case .int(let v): return Double(v)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let v) = self { return v }
        return nil
    }

    public var arrayValue: [TOMLValue]? {
        if case .array(let v) = self { return v }
        return nil
    }

    public var tableValue: [String: TOMLValue]? {
        if case .table(let v) = self { return v }
        return nil
    }
}

public struct TOMLParseError: Error, LocalizedError, Equatable, Sendable {
    public let line: Int
    public let message: String

    public init(line: Int, message: String) {
        self.line = line
        self.message = message
    }

    public var errorDescription: String? {
        "TOML parse error on line \(line): \(message)"
    }
}

/// Clean-room minimal TOML parser supporting:
/// - `#` line and inline comments
/// - `[table]` and `[nested.table]` headers
/// - `[[array_of_tables]]` headers
/// - Basic strings (`"..."` with escapes), literal strings (`'...'`)
/// - Booleans, signed integers, floating-point numbers (with `_` separators)
/// - Single-line and multi-line arrays (`[...]`) with trailing commas
public enum MinimalTOMLParser {
    public static func parse(_ input: String) throws -> [String: TOMLValue] {
        var root: [String: TOMLValue] = [:]
        var activePath: [PathComponent] = []

        let rawLines = input.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)

        var idx = 0
        while idx < rawLines.count {
            let lineNum = idx + 1
            let cleaned = stripComment(rawLines[idx]).trimmingCharacters(in: .whitespaces)
            idx += 1

            if cleaned.isEmpty {
                continue
            }

            // Array-of-tables header: [[name]]
            if cleaned.hasPrefix("[[") {
                guard cleaned.hasSuffix("]]") else {
                    throw TOMLParseError(line: lineNum, message: "Unclosed array-of-tables header")
                }
                let inner = String(cleaned.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                let keys = try parseKeyPath(inner, line: lineNum)
                let newIndex = try appendTableElement(in: &root, path: keys, line: lineNum)
                var path = keys.dropLast().map { PathComponent.key($0) }
                path.append(.arrayElement(keys.last!, newIndex))
                activePath = path
                continue
            }

            // Standard table header: [name]
            if cleaned.hasPrefix("[") {
                guard cleaned.hasSuffix("]") else {
                    throw TOMLParseError(line: lineNum, message: "Unclosed table header")
                }
                let inner = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                let keys = try parseKeyPath(inner, line: lineNum)
                try ensureTablePath(in: &root, path: keys, line: lineNum)
                activePath = keys.map { .key($0) }
                continue
            }

            // Key = Value assignment
            guard let eqIndex = findAssignmentEquals(in: cleaned) else {
                throw TOMLParseError(line: lineNum, message: "Expected 'key = value'")
            }

            let rawKey = String(cleaned[..<eqIndex]).trimmingCharacters(in: .whitespaces)
            let keyPath = try parseKeyPath(rawKey, line: lineNum)
            var valueText = String(cleaned[cleaned.index(after: eqIndex)...])
                .trimmingCharacters(in: .whitespaces)

            // Accumulate multiline array if bracket depth > 0
            if valueText.hasPrefix("[") {
                var depth = bracketDepth(of: valueText)
                while depth > 0 {
                    guard idx < rawLines.count else {
                        throw TOMLParseError(line: lineNum, message: "Unterminated array")
                    }
                    let nextLine = stripComment(rawLines[idx]).trimmingCharacters(in: .whitespaces)
                    idx += 1
                    if !nextLine.isEmpty {
                        valueText += " " + nextLine
                        depth = bracketDepth(of: valueText)
                    }
                }
                if depth < 0 {
                    throw TOMLParseError(line: lineNum, message: "Unexpected closing ']'")
                }
            }

            let parsedValue = try parseValue(valueText, line: lineNum)
            try setValue(
                parsedValue,
                in: &root,
                basePath: activePath,
                relativeKeys: keyPath,
                line: lineNum
            )
        }

        return root
    }

    private enum PathComponent {
        case key(String)
        case arrayElement(String, Int)
    }

    private static func stripComment(_ line: String) -> String {
        var inBasicString = false
        var inLiteralString = false
        var escaped = false
        var out = ""

        for ch in line {
            if inBasicString {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inBasicString = false
                }
            } else if inLiteralString {
                out.append(ch)
                if ch == "'" {
                    inLiteralString = false
                }
            } else {
                if ch == "#" {
                    break
                } else if ch == "\"" {
                    inBasicString = true
                    out.append(ch)
                } else if ch == "'" {
                    inLiteralString = true
                    out.append(ch)
                } else {
                    out.append(ch)
                }
            }
        }
        return out
    }

    private static func findAssignmentEquals(in line: String) -> String.Index? {
        var inBasicString = false
        var inLiteralString = false
        var escaped = false

        for i in line.indices {
            let ch = line[i]
            if inBasicString {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inBasicString = false }
            } else if inLiteralString {
                if ch == "'" { inLiteralString = false }
            } else {
                if ch == "\"" { inBasicString = true }
                else if ch == "'" { inLiteralString = true }
                else if ch == "=" { return i }
            }
        }
        return nil
    }

    private static func bracketDepth(of text: String) -> Int {
        var depth = 0
        var inBasic = false
        var inLiteral = false
        var escaped = false

        for ch in text {
            if inBasic {
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inBasic = false }
            } else if inLiteral {
                if ch == "'" { inLiteral = false }
            } else {
                switch ch {
                case "\"": inBasic = true
                case "'": inLiteral = true
                case "[": depth += 1
                case "]": depth -= 1
                default: break
                }
            }
        }
        return depth
    }

    private static func parseKeyPath(_ raw: String, line: Int) throws -> [String] {
        guard !raw.isEmpty else {
            throw TOMLParseError(line: line, message: "Empty key")
        }
        var parts: [String] = []
        var current = ""
        var inBasic = false
        var inLiteral = false
        var escaped = false

        for ch in raw {
            if inBasic {
                current.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inBasic = false }
            } else if inLiteral {
                current.append(ch)
                if ch == "'" { inLiteral = false }
            } else if ch == "." {
                parts.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                if ch == "\"" { inBasic = true }
                else if ch == "'" { inLiteral = true }
                current.append(ch)
            }
        }
        parts.append(current.trimmingCharacters(in: .whitespaces))

        return try parts.map { segment in
            if segment.isEmpty {
                throw TOMLParseError(line: line, message: "Empty key segment in '\(raw)'")
            }
            if segment.hasPrefix("\"") && segment.hasSuffix("\"") {
                return try parseBasicString(segment, line: line)
            }
            if segment.hasPrefix("'") && segment.hasSuffix("'") {
                return String(segment.dropFirst().dropLast())
            }
            for ch in segment {
                if !(ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
                    throw TOMLParseError(line: line, message: "Invalid bare key '\(segment)'")
                }
            }
            return segment
        }
    }

    private static func parseValue(_ raw: String, line: Int) throws -> TOMLValue {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else {
            throw TOMLParseError(line: line, message: "Missing value")
        }

        if s.hasPrefix("\"") {
            return .string(try parseBasicString(s, line: line))
        }
        if s.hasPrefix("'") {
            guard s.count >= 2 && s.hasSuffix("'") else {
                throw TOMLParseError(line: line, message: "Unterminated literal string")
            }
            return .string(String(s.dropFirst().dropLast()))
        }
        if s == "true" { return .bool(true) }
        if s == "false" { return .bool(false) }

        if s.hasPrefix("[") {
            guard s.hasSuffix("]") else {
                throw TOMLParseError(line: line, message: "Unterminated array")
            }
            let inner = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return .array([]) }
            let elements = try splitTopLevelComma(inner, line: line)
            let parsed = try elements.compactMap { elem -> TOMLValue? in
                let trimmed = elem.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { return nil }
                return try parseValue(trimmed, line: line)
            }
            return .array(parsed)
        }

        let numCandidate = s.replacingOccurrences(of: "_", with: "")
        if !numCandidate.contains("."), !numCandidate.contains("e"), !numCandidate.contains("E"),
           let intVal = Int(numCandidate)
        {
            return .int(intVal)
        }
        if let dblVal = Double(numCandidate), dblVal.isFinite {
            return .double(dblVal)
        }

        throw TOMLParseError(line: line, message: "Unsupported or invalid value '\(s)'")
    }

    private static func parseBasicString(_ raw: String, line: Int) throws -> String {
        guard raw.count >= 2 && raw.hasPrefix("\"") && raw.hasSuffix("\"") else {
            throw TOMLParseError(line: line, message: "Unterminated string literal")
        }
        let body = raw.dropFirst().dropLast()
        var out = ""
        var escaped = false
        for ch in body {
            if escaped {
                switch ch {
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                default:
                    throw TOMLParseError(line: line, message: "Unknown escape sequence '\\\(ch)'")
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else {
                out.append(ch)
            }
        }
        if escaped {
            throw TOMLParseError(line: line, message: "Trailing backslash in string")
        }
        return out
    }

    private static func splitTopLevelComma(_ text: String, line: Int) throws -> [String] {
        var result: [String] = []
        var current = ""
        var depth = 0
        var inBasic = false
        var inLiteral = false
        var escaped = false

        for ch in text {
            if inBasic {
                current.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { inBasic = false }
            } else if inLiteral {
                current.append(ch)
                if ch == "'" { inLiteral = false }
            } else {
                switch ch {
                case "\"":
                    inBasic = true
                    current.append(ch)
                case "'":
                    inLiteral = true
                    current.append(ch)
                case "[":
                    depth += 1
                    current.append(ch)
                case "]":
                    depth -= 1
                    if depth < 0 {
                        throw TOMLParseError(line: line, message: "Unmatched ']' in array")
                    }
                    current.append(ch)
                case "," where depth == 0:
                    result.append(current)
                    current = ""
                default:
                    current.append(ch)
                }
            }
        }
        result.append(current)
        return result
    }

    private static func ensureTablePath(
        in table: inout [String: TOMLValue],
        path: [String],
        line: Int
    ) throws {
        guard let head = path.first else { return }
        let tail = Array(path.dropFirst())

        if let existing = table[head] {
            guard var sub = existing.tableValue else {
                throw TOMLParseError(line: line, message: "'\(head)' is not a table")
            }
            try ensureTablePath(in: &sub, path: tail, line: line)
            table[head] = .table(sub)
        } else {
            var sub: [String: TOMLValue] = [:]
            try ensureTablePath(in: &sub, path: tail, line: line)
            table[head] = .table(sub)
        }
    }

    private static func appendTableElement(
        in table: inout [String: TOMLValue],
        path: [String],
        line: Int
    ) throws -> Int {
        guard let head = path.first else {
            throw TOMLParseError(line: line, message: "Empty array-of-tables path")
        }
        let tail = Array(path.dropFirst())

        if tail.isEmpty {
            var arr: [TOMLValue]
            if let existing = table[head] {
                guard let existingArr = existing.arrayValue else {
                    throw TOMLParseError(line: line, message: "'\(head)' is not an array of tables")
                }
                arr = existingArr
            } else {
                arr = []
            }
            arr.append(.table([:]))
            table[head] = .array(arr)
            return arr.count - 1
        } else {
            var sub = table[head]?.tableValue ?? [:]
            let idx = try appendTableElement(in: &sub, path: tail, line: line)
            table[head] = .table(sub)
            return idx
        }
    }

    private static func setValue(
        _ value: TOMLValue,
        in root: inout [String: TOMLValue],
        basePath: [PathComponent],
        relativeKeys: [String],
        line: Int
    ) throws {
        let fullPath = basePath + relativeKeys.map { PathComponent.key($0) }
        try setValueAtPath(value, in: &root, path: fullPath, line: line)
    }

    private static func setValueAtPath(
        _ value: TOMLValue,
        in table: inout [String: TOMLValue],
        path: [PathComponent],
        line: Int
    ) throws {
        guard let head = path.first else { return }
        let tail = Array(path.dropFirst())

        switch head {
        case .key(let key):
            if tail.isEmpty {
                table[key] = value
            } else {
                var sub = table[key]?.tableValue ?? [:]
                try setValueAtPath(value, in: &sub, path: tail, line: line)
                table[key] = .table(sub)
            }
        case .arrayElement(let key, let index):
            guard var arr = table[key]?.arrayValue,
                  index < arr.count,
                  var elementTable = arr[index].tableValue
            else {
                throw TOMLParseError(line: line, message: "Invalid array-of-tables target '\(key)'")
            }
            try setValueAtPath(value, in: &elementTable, path: tail, line: line)
            arr[index] = .table(elementTable)
            table[key] = .array(arr)
        }
    }
}
