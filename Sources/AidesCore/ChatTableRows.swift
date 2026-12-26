import Foundation

extension ChatTable {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: Int
        public let cells: [ComponentJSON]
    }

    public struct Sort: SortComparator {
        public let column: Int
        public var order: SortOrder

        public init(column: Int, order: SortOrder = .forward) {
            self.column = column
            self.order = order
        }

        public func compare(_ lhs: Row, _ rhs: Row) -> ComparisonResult {
            guard lhs.cells.indices.contains(column), rhs.cells.indices.contains(column) else { return .orderedSame }
            let a = lhs.cells[column], b = rhs.cells[column]
            if a == b { return .orderedSame }
            // Missing values stay at the end in either direction. No type
            // coercion: the text "002" is an identifier, not the number 2.
            if a == .null { return .orderedDescending }
            if b == .null { return .orderedAscending }
            let before = switch (a, b) {
            case (.number(let x), .number(let y)): x < y
            case (.string(let x), .string(let y)): x < y
            case (.bool(let x), .bool): !x
            case (.number, _), (.bool, .string): true
            default: false
            }
            return before == (order == .forward) ? .orderedAscending : .orderedDescending
        }
    }

    public func project(filters: [Int: String] = [:], sort: [Sort] = []) -> [Row] {
        let active = filters.filter { !$0.value.isEmpty }
        guard active.keys.allSatisfy(columns.indices.contains) else { return [] }
        let result = rows.enumerated().compactMap { index, cells -> Row? in
            for (column, filter) in active {
                let value = Self.text(cells[column])
                guard value.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive]) != nil else { return nil }
            }
            return Row(id: index, cells: cells)
        }
        return sort.isEmpty ? result : result.sorted(using: sort)
    }

    public static func text(_ cell: ComponentJSON) -> String {
        switch cell {
        case .string(let value): return value
        case .number(let n):
            let text = String(n)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        case .bool(let flag): return String(flag)
        case .null: return "null"
        case .object, .array: return ""
        }
    }

    public func csv(indices: [Int]) -> String {
        delimited(indices: indices, csv: true)
    }

    public func clipboard(indices: [Int]) -> String {
        delimited(indices: indices, csv: false)
    }

    private func delimited(indices: [Int], csv: Bool) -> String {
        let separator = csv ? "," : "\t"
        let newline = csv ? "\r\n" : "\n"
        func field(_ value: ComponentJSON) -> String {
            guard case .string(let text) = value else {
                return value == .null && csv ? "" : Self.text(value)
            }
            // Apply to headers too. Rejecting real negative numbers or
            // converting them to strings would corrupt the exported dataset.
            var safe = text
            if let first = text.unicodeScalars.first(where: { !$0.properties.isWhitespace }),
               "=+-@＝＋－＠".unicodeScalars.contains(first) {
                safe.insert("'", at: safe.startIndex)
            }
            if csv { return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            // Plain pasteboards are also used by spreadsheet apps. Embedded
            // separators must not produce a new, unguarded cell on paste.
            return safe.replacingOccurrences(of: "\t", with: "\\t")
                .replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\n", with: "\\n")
        }
        var result = columns.map { field(.string($0)) }.joined(separator: separator)
        for index in indices where rows.indices.contains(index) {
            result += newline + rows[index].map(field).joined(separator: separator)
        }
        return csv ? result + newline : result
    }
}
