import Foundation

extension DataTable {
    /// Encode a new working copy, then parse it again under the input limits.
    /// Verify both spelling and type against the explicitly projected cells.
    mutating func export(format: String) throws -> String {
        guard !rows.isEmpty else { throw TableIssue("empty") }
        var output = ""
        func append(_ part: String) throws {
            guard output.utf8.count + part.utf8.count <= Self.byteLimit else { throw FormatFailure.limit }
            output += part
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        func quote(_ text: String) throws -> String {
            String(decoding: try encoder.encode(text), as: UTF8.self)
        }
        switch format {
        case "csv":
            var protected = false
            func safe(_ value: String) -> String {
                let first = value.unicodeScalars.first { scalar in
                    !scalar.properties.isWhitespace && scalar.properties.generalCategory != .format &&
                        scalar.properties.generalCategory != .control
                }
                if value.utf8.first.map({ [9, 10, 13].contains($0) }) == true ||
                    first.map({ "=+-@＝＋－＠".unicodeScalars.contains($0) }) == true {
                    protected = true
                    return "'" + value
                }
                return value
            }
            func record(_ fields: [String]) throws {
                for (i, text) in fields.enumerated() {
                    if i > 0 { try append(",") }
                    try append("\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"")
                }
                try append("\r\n")
            }
            names = names.map(safe)
            guard Set(names).count == names.count else { throw TableIssue("duplicate") }
            try record(names)
            var converted = false
            for index in rows.indices {
                let row = try rows[index].map { cell in
                    guard cell.kind != .null else { throw TableIssue("nullCSV") }
                    if cell.kind != .string { converted = true }
                    return TableCell(safe(cell.text))
                }
                rows[index] = row
                try record(row.map(\.text))
            }
            if protected { notices.append("apostrophePrefix") }
            if converted { notices.append("typesToText") }
        case "json", "yaml":
            let json = format == "json"
            let keys = try names.map(quote)
            if json { try append("[\n") }
            for (i, row) in rows.enumerated() {
                if json { try append(i == 0 ? "  {" : ",\n  {") }
                for (j, cell) in row.enumerated() {
                    let prefix = json ? (j == 0 ? "" : ", ") : (j == 0 ? "- " : "  ")
                    let value = cell.kind == .string ? try quote(cell.text) : cell.text
                    try append(prefix + keys[j] + ": " + value + (json ? "" : "\n"))
                }
                if json { try append("}") }
            }
            if json { try append("\n]\n") }
        case "xml":
            func escape(_ text: String) throws -> String {
                guard text.unicodeScalars.allSatisfy({ $0.value >= 32 || [9, 10, 13].contains($0.value) }) else {
                    throw TableIssue("xmlControl")
                }
                return text.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                    .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "\r", with: "&#13;")
            }
            let keys = try names.map(escape)
            try append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<records>\n")
            for row in rows {
                try append("  <record>\n")
                for (i, cell) in row.enumerated() {
                    try append("    <field name=\"\(keys[i])\" type=\"\(cell.kind.rawValue)\">\(escape(cell.text))</field>\n")
                }
                try append("  </record>\n")
            }
            try append("</records>\n")
        default: throw FormatFailure.invalid
        }
        let check = try Self.parse(output, format: format, delimiter: "comma")
        guard names == check.names, rows == check.rows else { throw FormatFailure.failed }
        return output
    }
}
