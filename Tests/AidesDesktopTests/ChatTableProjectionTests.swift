import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatTableProjectionTests {
    private func source(_ records: [[String]], days: [Int]? = nil) throws -> ChatSourceTable {
        let lines = records.map { row in row.map { "\"" + $0 + "\"" }.joined(separator: ",") }
        let data = Data((lines.joined(separator: "\r\n") + "\r\n").utf8)
        var payload: [String: ComponentJSON] = ["key": .string("R1"), "sha256": .string(ArtifactFormat.digest(data))]
        if let days { payload["week"] = .array(days.map { .number(Double($0)) }) }
        let block = MessageBlock(id: "src1:R1:digest:table", kind: "table", fallback: "Data", payload: .object(payload),
                                 artifact: .init(id: UUID(), revision: 1))
        return try #require(ChatSourceTable(block: block, csv: data))
    }

    @Test func weekendFilterUsesSourceRowsAfterSortingAndDrivesExport() throws {
        let days = [6,1,3,0,4,5,2]
        let durations = ["45","40","20","25","30","65","55"]
        let records = days.enumerated().map { ["2026-12-\(21 + $1)", "Book", durations[$0]] }
        let input = try source([["day","activity","minutes"]] + records, days: days)
        func show(_ group: ChatTableGroup, _ filters: [Int: String] = [:]) -> ChatTableProjection {
            ChatTableProjection(table: input.table, source: input, filters: filters,
                                sort: [.init(column: 2, order: .reverse)], group: group)
        }
        let weekend = show(.weekend)
        #expect(weekend.rows.map(\.id) == [5,0])
        #expect(weekend.totals.first?.label(chinese: true) == "小计 110 分钟")
        #expect(show(.weekdays).totals.first?.amount == "170")
        #expect(show(.all).totals.first?.label(chinese: false) == "Total 280 min")
        #expect(show(.weekend, [0: "27"]).totals.first?.amount == "45")
        #expect(show(.all, [1: "No match"]).totals.isEmpty)
        let exported = input.table.csv(indices: weekend.rows.map(\.id))
        #expect(exported == "\"day\",\"activity\",\"minutes\"\r\n\"2026-12-26\",\"Book\",65\r\n\"2026-12-27\",\"Book\",45\r\n")
        let destination = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: destination) }
        try PlotExport.write(Data(exported.utf8), to: destination)
        #expect(throws: (any Error).self) {
            try PlotExport.write(Data(input.table.csv(indices: [1]).utf8), to: destination)
        }
        #expect(try String(contentsOf: destination, encoding: .utf8) == exported)
        #expect(input.table.clipboard(indices: [weekend.rows[0].id]) == "day\tactivity\tminutes\n2026-12-26\tBook\t65")
    }

    @Test func zeroAndAbsentAndMissingNeverCollapseIntoOneValue() throws {
        let input = try source([["day","minutes"], ["2026-12-26","0"], ["2026-12-22",""]], days: [5,1])
        let partial = ChatTableProjection(table: input.table, source: input, filters: [:], sort: [], group: .weekend)
        #expect(partial.totals.first?.label(chinese: true) == "小计 0 分钟，缺失 1 项")
        let empty = ChatTableProjection(table: input.table, source: input, filters: [:], sort: [], group: .weekdays)
        #expect(empty.totals.first?.amount == nil)
        #expect(empty.totals.first?.missing == 5)
    }

    @Test func categoryGroupsAndUnitsDoNotCombineCurrenciesOrTrustGeneratedData() throws {
        let input = try source([["category","amount","currency"], ["a","0.1","USD"], ["b","7","CNY"], ["a","0.2","USD"]])
        let all = ChatTableProjection(table: input.table, source: input, filters: [:], sort: [], group: .all)
        #expect(all.groups == [.all, .category(0, "a"), .category(0, "b")])
        #expect(all.totals.isEmpty)
        let a = ChatTableProjection(table: input.table, source: input, filters: [:], sort: [], group: .category(0, "a"))
        #expect(a.totals.first?.amount == "0.3")
        let generated = ChatTableProjection(table: input.table, source: nil, filters: [0: "a"], sort: [], group: .all)
        #expect(generated.groups.isEmpty && generated.totals.isEmpty)
    }
}
