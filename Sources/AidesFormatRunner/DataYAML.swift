import Foundation

extension DataTable {
    /// Only block mappings and lists of mappings. No tag, anchor, merge,
    /// expression or object constructors are ever passed to a YAML runtime.
    static func parseYAML(_ source: String) throws -> Self {
        var table = Self()
        var keys = [String](), values = [TableCell]()
        var list = false, marker = false, ended = false, line = 0
        func finish() throws {
            if !keys.isEmpty {
                try table.append(keys, values, line: line)
                keys.removeAll(keepingCapacity: true)
                values.removeAll(keepingCapacity: true)
            }
        }
        // Reject before split allocates one Substring per line, including Unicode separators.
        guard source.lazy.filter(\.isNewline).prefix(60_000).count < 60_000 else { throw FormatFailure.limit }
        for raw in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            line += 1
            guard line <= 60_000, raw.utf8.count <= 400_000 else { throw FormatFailure.limit }
            let trimmed = raw.drop(while: { $0 == " " })
            if trimmed.isEmpty || trimmed.first == "#" { continue }
            guard !ended, !raw.contains("\t") else { throw TableIssue("yaml", line, 1) }
            if raw == "---", !marker, keys.isEmpty, table.rows.isEmpty { marker = true; continue }
            if raw == "..." { ended = true; continue }
            if raw.hasPrefix("- ") {
                guard list || keys.isEmpty else { throw TableIssue("shape", line, 1) }
                try finish()
                list = true
            } else if (list && !raw.hasPrefix("  ")) || (!list && raw.first == " ") {
                throw TableIssue("indent", line, 1)
            }
            let pair = list ? raw.dropFirst(2) : raw
            guard !pair.isEmpty, pair.first != " " else { throw TableIssue("indent", line, 1) }
            guard keys.count < 64 else { throw FormatFailure.limit }
            let (key, cell) = try yamlPair(String(pair), line: line)
            guard !keys.contains(key) else { throw TableIssue("duplicate", line, 1) }
            keys.append(key)
            values.append(cell)
        }
        try finish()
        if !list { table.notices.append("singleRecord") }
        return table
    }

    private static func yamlPair(_ pair: String, line: Int) throws -> (String, TableCell) {
        let bytes = Array(pair.utf8)
        func isEnd(_ i: Int) -> Bool { i == bytes.count || bytes[i] == 32 }
        var quote: UInt8?, colon: Int?, end = bytes.count, i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if let current = quote {
                if current == 34, byte == 92 { i += 1 }
                else if current == byte {
                    if current == 39, i + 1 < bytes.count, bytes[i + 1] == 39 { i += 1 }
                    else { quote = nil }
                }
            } else if byte == 35, i > 0, bytes[i - 1] == 32 {
                end = i
                break
            } else if byte == 58, isEnd(i + 1) {
                guard colon == nil else { throw TableIssue("nested", line, i + 1) }
                colon = i
            } else if (byte == 34 || byte == 39), i == 0 || bytes[i - 1] == 32 {
                quote = byte
            }
            i += 1
        }
        guard quote == nil, let colon, colon > 0 else { throw TableIssue("yaml", line, 1) }
        func scalar(_ bytes: ArraySlice<UInt8>) throws -> TableCell {
            let value = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " "))
            guard let first = value.first else { return TableCell("null", .null) }
            if first == "\"" {
                guard let text = try? JSONDecoder().decode(String.self, from: Data(value.utf8)) else {
                    throw TableIssue("quote", line, 1)
                }
                return TableCell(text)
            }
            if first == "'" {
                guard value.count >= 2, value.last == "'" else { throw TableIssue("quote", line, 1) }
                let text = value.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
                guard "'" + text.replacingOccurrences(of: "'", with: "''") + "'" == value else {
                    throw TableIssue("quote", line, 1)
                }
                return TableCell(text)
            }
            guard !"!&*[]{}|>%@\u{60}#,?".contains(first), !value.hasPrefix("- "), value != "-",
                  value != "<<", value != "---" else { throw TableIssue("unsafeYAML", line, 1) }
            if value == "~" || ["Null", "NULL"].contains(value) { return TableCell("null", .null) }
            if ["True", "False", "TRUE", "FALSE"].contains(value) { return TableCell(value.lowercased(), .boolean) }
            return TableCell.token(value) ?? TableCell(value)
        }
        let name = try scalar(bytes[..<colon])
        guard name.kind == .string else { throw TableIssue("field", line, 1) }
        return try (name.text, scalar(bytes[(colon + 1)..<end]))
    }
}
