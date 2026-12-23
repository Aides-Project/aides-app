import Foundation

extension DataTable {
    mutating func apply(_ params: [String: String]) throws {
        let op = params["filterOp"] ?? "eq"
        let direction = params["direction"] ?? "asc"
        let compare = params["compare"] ?? "text"
        guard ["eq", "ne", "contains", "gt", "ge", "lt", "le", "empty"].contains(op),
              ["asc", "desc"].contains(direction), ["text", "numeric"].contains(compare) else {
            throw FormatFailure.invalid
        }
        func index(_ field: String) throws -> Int {
            guard let result = names.firstIndex(of: field) else { throw TableIssue("unknownField") }
            return result
        }
        if let filter = params["filterField"] {
            let i = try index(filter)
            let value = params["filterValue"] ?? ""
            let target = TableDecimal(value)
            rows = try rows.filter { row in
                let cell = row[i]
                if op == "empty" { return cell.empty }
                if cell.kind == .null { return false }
                if op == "contains" { return cell.text.contains(value) }
                let equal: Bool, less: Bool
                if compare == "numeric" {
                    if cell.empty { return false }
                    guard let target, let decimal = TableDecimal(cell.text) else { throw TableIssue("numeric") }
                    equal = decimal == target
                    less = decimal < target
                } else {
                    equal = cell.text == value
                    less = cell.text < value
                }
                switch op {
                case "eq": return equal
                case "ne": return !equal
                case "gt": return !less && !equal
                case "ge": return !less
                case "lt": return less
                case "le": return less || equal
                default: throw FormatFailure.invalid
                }
            }
            notices.append("filtered")
        } else if params["filterValue"] != nil {
            throw TableIssue("unknownField")
        }
        if let field = params["sortField"] {
            let i = try index(field)
            let decimals: [TableDecimal?] = try rows.map { row in
                guard compare == "numeric", !row[i].empty else { return nil }
                guard let value = TableDecimal(row[i].text) else { throw TableIssue("numeric") }
                return value
            }
            let order = rows.indices.sorted { a, b in
                if rows[a][i].empty != rows[b][i].empty { return rows[b][i].empty }
                let (l, r) = direction == "asc" ? (a, b) : (b, a)
                if let left = decimals[l], let right = decimals[r] { return left < right }
                return rows[l][i].text < rows[r][i].text
            }
            rows = order.map { rows[$0] }
        }
        if params["renameFrom"] != nil || params["renameTo"] != nil {
            guard let from = params["renameFrom"], let to = params["renameTo"] else { throw TableIssue("rename") }
            try Self.checkName(to)
            let i = try index(from)
            guard !names.contains(to) || from == to else { throw TableIssue("duplicate") }
            names[i] = to
        }
        if let selected = params["columns"] {
            let columns = selected.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard Set(columns).count == columns.count else { throw TableIssue("duplicate") }
            let indices = try columns.map(index)
            if columns.count != names.count { notices.append("omittedColumns") }
            names = columns
            rows = rows.map { row in indices.map { row[$0] } }
        }
    }
}
