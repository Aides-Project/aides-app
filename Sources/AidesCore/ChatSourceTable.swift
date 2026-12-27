import Foundation

/// A source table has no inline data. A verified CSV must match the pinned
/// block and contain exactly the canonical format emitted by the host.
package struct ChatSourceTable: Equatable, Sendable {
    package let table: ChatTable
    package let digest: String
    /// ISO weekday offsets by original row index, only for a checked week.
    package let week: [Int]?

    package init?(block: MessageBlock, csv: Data) {
        let parts = block.id.split(separator: ":", omittingEmptySubsequences: false)
        guard block.kind == "table", block.artifact != nil, block.text == nil,
              parts.count == 4, parts[0] == "src1", !parts[3].isEmpty,
              let payload = block.payload?.objectValue,
              Set(payload.keys).isSubset(of: ["key","sha256","types","week"]),
              let key = payload["key"]?.stringValue, key == parts[1],
              key.wholeMatch(of: #/R[1-9][0-9]{0,6}/#) != nil,
              let digest = payload["sha256"]?.stringValue,
              ArtifactFormat.csv.accepts(csv), ArtifactFormat.digest(csv) == digest,
              let records = Self.parse(csv), let names = records.first else { return nil }
        let values = records.dropFirst()
        var week: [Int]?
        if let group = payload["week"] {
            let days = group.arrayValue?.compactMap(\.intValue)
            guard let days, days.count == group.arrayValue?.count, days.count == values.count,
                  Set(days).count == days.count, days.allSatisfy((0..<7).contains) else { return nil }
            week = days
        }
        let cells: [[ComponentJSON]]
        if let types = payload["types"] {
            guard let schema = types.stringValue, schema.utf8.count == values.count * names.count else { return nil }
            var kinds = schema.utf8.makeIterator()
            var result = [[ComponentJSON]]()
            for row in values {
                var typed = [ComponentJSON]()
                for value in row {
                    switch kinds.next() {
                    case 115: typed.append(.string(value)) // s
                    case 110: // n
                        guard let n = Double(value), n.isFinite, String(n) == value else { return nil }
                        typed.append(.number(n))
                    case 45 where value.isEmpty: typed.append(.null)
                    default: return nil
                    }
                }
                result.append(typed)
            }
            cells = result
        } else {
            // CSV has no declared types. Coerce only homogeneous, losslessly
            // representable numeric columns. Never turn 001 or a mixed ID into 1.
            let numeric = names.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            let measures = Set(names.indices.filter { i in
                !["id", "key", "code", "编号", "代码"].contains(numeric[i]) &&
                values.allSatisfy { $0[i].isEmpty || Self.number($0[i]) != nil }
            })
            cells = values.map { row in
                row.enumerated().map { i, text in
                    if text.isEmpty { return .null }
                    if measures.contains(i), let n = Double(text) { return .number(n) }
                    return .string(text)
                }
            }
        }
        guard let table = ChatTable(columns: names, rows: cells) else { return nil }
        self.table = table
        self.digest = digest
        self.week = week
    }

    private static func number(_ text: String) -> Double? {
        guard text.utf8.count <= 32, text.wholeMatch(of: #/[+-]?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?/#) != nil,
              let n = Double(text), n.isFinite, abs(n) <= 1e12 else { return nil }
        let posix = Locale(identifier: "en_US_POSIX")
        guard let decimal = Decimal(string: text, locale: posix),
              decimal == Decimal(string: String(n), locale: posix) else { return nil }
        return n
    }

    /// Only the host's quoted, CRLF-terminated CSV dialect. Scan bytes so
    /// combining characters cannot hide a delimiter or quote.
    private static func parse(_ bytes: Data) -> [[String]]? {
        var rows = [[String]](), row = [String](), value = [UInt8]()
        var iterator = bytes.makeIterator()
        while let start = iterator.next() {
            guard start == 34, row.count < 24 else { return nil }
            value.removeAll(keepingCapacity: true)
            while true {
                guard let byte = iterator.next(), byte != 13, byte != 10 else { return nil }
                if byte == 34 {
                    guard let next = iterator.next() else { return nil }
                    if next != 34 {
                        guard let text = String(bytes: value, encoding: .utf8) else { return nil }
                        row.append(text)
                        if next == 13 {
                            guard iterator.next() == 10, row.count == (rows.first?.count ?? row.count),
                                  rows.count * row.count <= MessagePresentationLimits.maxTableCells else { return nil }
                            rows.append(row)
                            row = []
                        } else if next != 44 { return nil }
                        break
                    }
                }
                guard value.count < 4096 else { return nil }
                value.append(byte)
            }
        }
        guard row.isEmpty, rows.count > 1 else { return nil }
        return rows
    }
}
