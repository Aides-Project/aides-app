import AppKit
import Testing
@testable import AidesDesktop

struct ChatMarkdownTableTests {
    @Test func explicitAlignmentWinsAndAllRowsInformWidths() throws {
        let source = """
        | ID | Amount | Literal | Middle | Description | Mixed |
        | --- | --- | :--- | :---: | ---: | --- |
        """ + "\n" + (1...20).map { row in
            let last = row == 20
            let value = last ? "A long line deliberately held until the last page" : "a"
            let code = last ? "X15" : "15"
            return "| 00\(row) | -\(row).5 | \(row) | \(row) | \(value) | \(code) |"
        }.joined(separator: "\n")
        let document = ChatMarkdownDocument(source)
        guard case .table(let table) = document.sections.first else {
            Issue.record("Expected a Markdown table")
            return
        }
        let pages = ChatMarkdownPage(table, index: 0).count
        #expect(pages > 1)
        let metrics = ChatReadingMetrics(bodySize: 16)
        let first = ChatTableLayout(markdown: table, columns: table.columns.indices, metrics: metrics)
        #expect(first.columns.map(\.numeric) == [false, true, true, true, false, false])
        #expect(first.columns.map(\.alignment) == [.left, .right, .left, .center, .right, .left])
        #expect(first.columns[4].ideal > 240)
        for index in 1..<pages {
            let page = ChatMarkdownPage(table, index: index)
            let layout = ChatTableLayout(markdown: table, columns: page.columns, metrics: metrics)
            #expect(layout.widths(available: 704) == first.widths(available: 704))
        }
    }

    @Test func numberInferenceRejectsAmbiguousIdentifiers() {
        for value in ["0", "23", "-3.5", "−0.5", "+2", "60%"] {
            #expect(ChatTableLayout.isDecimal(value))
        }
        for value in ["", "001", "00.3", "5/7", "A123", "1,2", "2026-12-27", "$15", "3."] {
            #expect(!ChatTableLayout.isDecimal(value))
        }
    }
}
