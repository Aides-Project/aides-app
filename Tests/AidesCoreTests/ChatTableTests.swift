import AidesCore
import Testing

struct ChatTableTests {
    @Test func dimensionsTypesAndBudgets() {
        let row: [ComponentJSON] = [.null]
        let limit = MessagePresentationLimits.maxTableCells
        #expect(ChatTable(columns: ["A"], rows: Array(repeating: row, count: limit)) != nil)
        #expect(ChatTable(columns: ["A"], rows: Array(repeating: row, count: limit + 1)) == nil)
        #expect(ChatTable(columns: ["A"], rows: []) != nil)
        #expect(ChatTable(columns: [], rows: []) == nil)
        #expect(ChatTable(columns: ["A", " A "], rows: []) == nil)
        #expect(ChatTable(columns: [" "], rows: []) == nil)
        #expect(ChatTable(columns: ["A"], rows: [row], totalRows: 0) == nil)
        let invalid: [ComponentJSON] = [.number(.nan), .number(.infinity), .array([]), .object([:]),
                                        .string("a\u{0}b"), .string(String(repeating: "a", count: 4097))]
        for cell in invalid {
            #expect(ChatTable(columns: ["A"], rows: [[cell]]) == nil)
        }
        let large = Array(repeating: Array(repeating: ComponentJSON.null, count: 3), count: 4_096)
        #expect(ChatTable(chartColumns: ["A", "B", "C"], rows: large) != nil)
        #expect(ChatTable(columns: ["A", "B", "C"], rows: large) == nil)
        #expect(ChatTable(chartColumns: ["A", "B", "C"], rows: large + [large[0]]) == nil)
    }
}

extension ChatTableTests {
    @Test func typedSortStableSelectionAndFilteredProjection() throws {
        let table = try #require(ChatTable(columns: ["Item", "Cost (USD)"], rows: [
            [.string("Tea"), .number(10)], [.string("Coffee"), .number(2)],
            [.string("Green tea"), .number(-10)], [.string("Tea"), .null],
            [.string("Tea"), .number(10)], [.string("Mint"), .bool(true)],
            [.string("Coffee"), .bool(false)], [.string("Tea"), .string("002")]
        ]))
        let ascending = table.project(sort: [.init(column: 1)])
        #expect(ascending.map(\.id) == [2, 1, 0, 4, 6, 5, 7, 3])
        let descending = table.project(filters: [0: "tea", 1: "10"], sort: [.init(column: 1, order: .reverse)])
        #expect(descending.map(\.id) == [0, 4, 2])
        #expect(table.project(filters: [0: "gone"]).isEmpty)
        #expect(table.project().map(\.cells) == table.rows)
        #expect(table.clipboard(indices: [2, 3]) == "Item\tCost (USD)\nGreen tea\t-10\nTea\tnull")
    }

    @Test func formulaLikeTextStaysInertAndNumbersAndDatesStayIntact() throws {
        let table = try #require(ChatTable(columns: ["=header", "Value"], rows: [
            [.string(" \t+foo"), .number(-30.25)], [.string("2026-02-01T02:01:00Z"), .null],
            [.string("x,\"q\"\r\n@more"), .bool(false)], [.string("＝1"), .string("-1")],
            [.string("<script>"), .string("safe\t=1")]
        ]))
        let csv = table.csv(indices: [0, 1, 2, 3])
        #expect(csv == "\"'=header\",\"Value\"\r\n\"' \t+foo\",-30.25\r\n\"2026-02-01T02:01:00Z\",\r\n\"x,\"\"q\"\"\r\n@more\",false\r\n\"'＝1\",\"'-1\"\r\n")
        #expect(table.clipboard(indices: [4]) == "'=header\tValue\n<script>\tsafe\\t=1")
        #expect(table.rows.last?[1] == .string("safe\t=1"))
    }
}
