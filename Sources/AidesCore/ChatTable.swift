import Foundation

/// A table has no addressable resources or expressions. The column label
/// includes its unit so it stays attached during selection, copy and export.
public struct ChatTable: Equatable, Sendable {
    public let columns: [String]
    public let rows: [[ComponentJSON]]
    /// A partial table always represents a prefix, before local sorting.
    public let totalRows: Int

    public init?(_ payload: ComponentJSON) {
        guard let fields = payload.objectValue, Set(fields.keys).isSubset(of: ["columns", "rows", "totalRows"]),
              let labels = fields["columns"]?.arrayValue, (1...32).contains(labels.count),
              let values = fields["rows"]?.arrayValue,
              values.count <= MessagePresentationLimits.maxTableCells / labels.count,
              fields["totalRows"] == nil || fields["totalRows"]?.intValue != nil else { return nil }
        let columns = labels.compactMap(\.stringValue)
        let rows = values.compactMap(\.arrayValue)
        guard columns.count == labels.count, rows.count == values.count else { return nil }
        self.init(columns: columns, rows: rows, totalRows: fields["totalRows"]?.intValue)
    }

    public init?(columns: [String], rows: [[ComponentJSON]], totalRows: Int? = nil) {
        guard (1...32).contains(columns.count),
              rows.count <= MessagePresentationLimits.maxTableCells / columns.count else { return nil }
        self.init(validating: columns, rows: rows, total: totalRows ?? rows.count,
                  budget: MessagePresentationLimits.maxBytes)
    }

    /// Local projection of an already-validated chart artifact. These rows
    /// never go into a message, whose independent inline limit still applies.
    public init?(chartColumns: [String], rows: [[ComponentJSON]]) {
        guard (1...12).contains(chartColumns.count), rows.count <= 4_096 else { return nil }
        self.init(validating: chartColumns, rows: rows, total: rows.count, budget: 2 << 20)
    }

    private init?(validating columns: [String], rows: [[ComponentJSON]], total: Int, budget: Int) {
        guard total >= rows.count, total <= 9_007_199_254_740_991 else { return nil }
        var seen = Set<String>()
        for name in columns {
            guard name.utf8.count <= 256, Self.printable(name),
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(name.trimmingCharacters(in: .whitespacesAndNewlines)).inserted else { return nil }
        }
        var remaining = budget
        for values in rows {
            guard values.count == columns.count else { return nil }
            for cell in values {
                switch cell {
                case .string(let text):
                    remaining -= text.utf8.count
                    guard remaining >= 0, text.utf8.count <= 4_096, Self.printable(text) else { return nil }
                case .number(let n): guard n.isFinite else { return nil }
                case .null, .bool: break
                case .object, .array: return nil
                }
            }
        }
        self.columns = columns
        self.rows = rows
        totalRows = total
    }

    private static func printable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\r" || $0 == "\t" || $0 == "\u{200D}"
        }
    }
}
