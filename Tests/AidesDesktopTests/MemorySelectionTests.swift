import SwiftUI
import Testing
@testable import AidesDesktop

struct MemorySelectionTests {
    @Test func aCaretAndAnInvalidatedSelectionAreDistinctFromAValidExcerpt() {
        let text = "Unrelated. 会议📆. Other private details"
        let range = text.range(of: "会议📆")!
        let selection = TextSelection(range: range)
        #expect(selection.memoryExcerpt(in: text) == "会议📆")
        #expect(selection.memoryExcerpt(in: "x") == "")
        #expect(TextSelection(insertionPoint: range.upperBound).memoryExcerpt(in: text) == nil)
    }
}
