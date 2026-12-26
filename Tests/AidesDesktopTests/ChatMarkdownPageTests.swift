import Foundation
import Testing
@testable import AidesDesktop

@Test func longTablePagesPreserveHeaderSelectionAndAllData() async throws {
    for (width, height) in [(2, 500), (35, 29), (1, 1)] {
        func row(_ prefix: String) -> String {
            "| " + (0..<width).map { "\(prefix)-\($0)" }.joined(separator: " | ") + " |\n"
        }
        let source = row("head") + String(repeating: "| --- ", count: width) + "|\n" +
            (1...height).map { row(String($0)) }.joined()
        let document = try #require(await ChatMarkdownDocument.parse(source))
        guard case let .table(table) = document.sections.first else {
            Issue.record("Missing table")
            return
        }
        let first = ChatMarkdownPage(table, index: -8)
        #expect(first.index == 0)
        #expect(ChatMarkdownPage(table, index: .max).index == first.count - 1)
        var cells = Set<String>()
        for index in 0..<first.count {
            let page = ChatMarkdownPage(table, index: index)
            #expect(page.rows.first == 0)
            #expect(page.rows.count * page.columns.count <= 60)
            for column in page.columns {
                let heading = try #require(table.rows[0].cells[column])
                #expect(String(heading.characters) == "head-\(column)")
                for row in page.rows.dropFirst() {
                    let cell = try #require(table.rows[row].cells[column])
                    let value = String(cell.characters)
                    #expect(value == "\(row)-\(column)")
                    #expect(cells.insert(value).inserted)
                }
            }
        }
        #expect(cells.count == width * height)
    }
}
