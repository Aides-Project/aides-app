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
