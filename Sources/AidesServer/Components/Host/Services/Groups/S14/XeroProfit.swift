import AidesCore
import Foundation

extension XeroReader {
    /// Fetch one standard, non-comparative report. Account IDs embedded in
    /// attributes and the original payload never cross the service boundary.
    func profit() async throws -> [String:CJ] {
        let reply = try await accounting([
            .init(name: "fromDate", value: scope.from), .init(name: "toDate", value: scope.to),
            .init(name: "standardLayout", value: "true"),
            .init(name: "paymentsOnly", value: scope.basis == "cash" ? "true" : "false")
        ])
        guard let reports = reply.json["Reports"]?.arrayValue, reports.count == 1,
              let report = reports.first, report["ReportType"] == .string("ProfitAndLoss"),
              let titles = report["ReportTitles"]?.arrayValue, (1...8).contains(titles.count),
              let rows = report["Rows"]?.arrayValue else { throw ComponentAdapterError.invalid }

        func text(_ field: CJ?) throws -> String {
            guard let string = field?.stringValue, string.utf8.count <= 384,
                  string.rangeOfCharacter(from: .controlCharacters) == nil else { throw ComponentAdapterError.invalid }
            return string
        }
        for title in titles { _ = try text(title) }
        var items = [CJ]()
        func visit(_ rows: [CJ], depth: Int) throws {
            for row in rows {
                guard depth <= 8, items.count < 1600 else { throw ComponentAdapterError.limit }
                guard let kind = row["RowType"]?.stringValue else { throw ComponentAdapterError.invalid }
                var item: [String:CJ] = ["kind": .string(kind), "depth": .int(depth)]
                switch kind {
                case "Section":
                    guard let children = row["Rows"]?.arrayValue else { throw ComponentAdapterError.invalid }
                    item["label"] = .string(try text(row["Title"] ?? .string("")))
                    items.append(.object(item))
                    try visit(children, depth: depth + 1)
                case "Header", "Row", "SummaryRow":
                    guard let cells = row["Cells"]?.arrayValue, cells.count == 2, row["Rows"] == nil,
                          cells.allSatisfy({ $0.objectValue != nil }) else { throw ComponentAdapterError.invalid }
                    item["label"] = .string(try text(cells[0]["Value"] ?? .string("")))
                    if let value = cells[1]["Value"] {
                        item["value"] = .string(try text(value))
                    }
                    items.append(.object(item))
                default: throw ComponentAdapterError.invalid
                }
            }
        }
        try visit(rows, depth: 0)
        let start = (scope.page - 1) * 40
        guard start == 0 || start < items.count else { throw ComponentAdapterError.conflict }
        var output: [String:CJ] = [
            "basis": .string(scope.basis), "from": .string(scope.from), "to": .string(scope.to),
            "titles": .array(titles), "items": .array(Array(items.dropFirst(start).prefix(40)))
        ]
        if items.count > start + 40 { output["next"] = .string(String(scope.page + 1)) }
        return output
    }
}
