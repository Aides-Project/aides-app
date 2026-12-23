import Foundation

struct TableIssue: Error {
    let code: String
    let line: Int
    let column: Int
    init(_ code: String, _ line: Int = 0, _ column: Int = 0) {
        self.code = code
        self.line = line
        self.column = column
    }
}

/// Numbers are tokens, never binary floating point. No inferred types for CSV and XML text.
struct TableCell: Hashable {
    enum Kind: String { case string, boolean, number, null }
    let text: String
    let kind: Kind
    init(_ text: String, _ kind: Kind = .string) {
        self.text = text
        self.kind = kind
    }

    static func token(_ text: String) -> Self? {
        if text == "null" { return Self(text, .null) }
        if text == "true" || text == "false" { return Self(text, .boolean) }
        if text.wholeMatch(of: /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/) != nil {
            return Self(text, .number)
        }
        return nil
    }

    var empty: Bool { kind == .null || text.isEmpty }
}

struct DataTable: Equatable {
    static let byteLimit = 4 << 20
    var names = [String]()
    var rows = [[TableCell]]()
    var notices = [String]()
    var delimiter = ""

    static func checkName(_ name: String, line: Int = 0) throws {
        guard name.utf8.count <= 128 else { throw FormatFailure.limit }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.unicodeScalars.contains(where: { $0.value < 32 }) else { throw TableIssue("field", line, 1) }
    }

    mutating func append(_ keys: [String], _ values: [TableCell], line: Int) throws {
        guard !keys.isEmpty, keys.count == values.count else { throw TableIssue("shape", line, 1) }
        guard keys.count <= 64, rows.count < 10_000, (rows.count + 1) * keys.count <= 50_000,
              values.allSatisfy({ $0.text.utf8.count <= 65536 }) else { throw FormatFailure.limit }
        if names.isEmpty {
            for name in keys { try Self.checkName(name, line: line) }
            guard Set(keys).count == keys.count else { throw TableIssue("duplicate", line, 1) }
            names = keys
        }
        if names == keys {
            rows.append(values)
        } else {
            guard Set(keys).count == keys.count else { throw TableIssue("duplicate", line, 1) }
            let record = Dictionary(uniqueKeysWithValues: zip(keys, values))
            guard Set(keys) == Set(names) else { throw TableIssue("shape", line, 1) }
            rows.append(names.compactMap { record[$0] })
        }
    }

    static let separators: [String: UInt8] = ["comma": 44, "semicolon": 59, "tab": 9, "pipe": 124]

    static func detect(_ source: String) -> String {
        let start = source.drop(while: { $0.isWhitespace })
        if start.first == "<" { return "xml" }
        if start.first == "[" || start.first == "{" { return "json" }
        let first = start.prefix(while: { !$0.isNewline })
        if first.hasPrefix("- ") || first == "---" || first.first == "#" ||
            (first.contains(": ") && !first.contains(where: { ",;|\t".contains($0) })) {
            return "yaml"
        }
        return "csv"
    }

    static func parse(_ source: String, format: String, delimiter: String) throws -> Self {
        guard !source.utf8.contains(0) else { throw TableIssue("encoding", 1, 1) }
        guard !source.isEmpty else { throw TableIssue("empty", 1, 1) }
        guard source.utf8.count <= byteLimit else { throw FormatFailure.limit }
        var table: Self
        switch format {
        case "csv": table = try parseCSV(source, delimiter: delimiter)
        case "json": table = try TableJSON(source).parse()
        case "yaml": table = try parseYAML(source)
        case "xml": table = try TableXML().parse(source)
        default: throw FormatFailure.invalid
        }
        guard !table.rows.isEmpty else { throw TableIssue("empty", 1, 1) }
        return table
    }

    private static func parseCSV(_ source: String, delimiter: String) throws -> Self {
        let bytes = Array(source.utf8)
        var table = Self()
        if delimiter == "auto" {
            var quoted = false
            var seen = Set<UInt8>()
            for byte in bytes {
                if byte == 34 { quoted.toggle() }
                if !quoted {
                    if byte == 10 || byte == 13 { break }
                    if separators.values.contains(byte) { seen.insert(byte) }
                }
            }
            guard seen.count < 2 else { throw TableIssue("delimiter", 1, 1) }
            table.delimiter = separators.first(where: { $0.value == seen.first })?.key ?? "comma"
        } else {
            table.delimiter = delimiter
        }
        guard let separator = separators[table.delimiter] else { throw FormatFailure.invalid }
        var i = 0, line = 1, startLine = 1
        while i < bytes.count {
            let rowLine = line
            var row = [TableCell]()
            while true {
                guard row.count < 64 else { throw FormatFailure.limit }
                var cell = [UInt8]()
                if i < bytes.count, bytes[i] == 34 {
                    i += 1
                    while true {
                        guard i < bytes.count else { throw TableIssue("quote", line, i - startLine + 2) }
                        let byte = bytes[i]
                        i += 1
                        if byte == 34 {
                            if i == bytes.count || bytes[i] != 34 { break }
                            i += 1
                        }
                        if byte == 10 { line += 1; startLine = i + 1 }
                        cell.append(byte)
                        guard cell.count <= 65536 else { throw FormatFailure.limit }
                    }
                } else {
                    while i < bytes.count, bytes[i] != separator, bytes[i] != 10, bytes[i] != 13 {
                        guard bytes[i] != 34 else { throw TableIssue("quote", line, i - startLine + 2) }
                        cell.append(bytes[i])
                        guard cell.count <= 65536 else { throw FormatFailure.limit }
                        i += 1
                    }
                }
                row.append(TableCell(String(decoding: cell, as: UTF8.self)))
                if i == bytes.count { break }
                let next = bytes[i]
                i += 1
                if next == separator { continue }
                guard next == 10 || next == 13 else { throw TableIssue("quote", line, i - startLine + 1) }
                if next == 13, i < bytes.count, bytes[i] == 10 { i += 1 }
                line += 1
                startLine = i + 1
                break
            }
            if table.names.isEmpty {
                table.names = row.map(\.text)
                for name in table.names { try checkName(name, line: rowLine) }
                guard Set(table.names).count == row.count else { throw TableIssue("duplicate", rowLine, 1) }
            } else {
                try table.append(table.names, row, line: rowLine)
            }
        }
        table.notices += ["csvText", "emptyString"]
        return table
    }
}
