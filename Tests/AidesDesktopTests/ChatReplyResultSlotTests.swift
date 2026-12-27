import AidesCore
import Testing
@testable import AidesDesktop

struct ChatReplyResultSlotTests {
    @MainActor @Test func resultsComeBeforeTrailingFilesAndSourcesOnly() {
        func boundary(_ kinds: [String]) -> Int {
            let blocks = kinds.enumerated().map { MessageBlock(id: "b\($0.offset)", kind: $0.element, fallback: "Text") }
            return ChatReplyResultSlot.boundary(in: blocks)
        }
        #expect(boundary([]) == 0)
        #expect(boundary(["markdown", "file", "citation", "citation"]) == 1)
        #expect(boundary(["file", "citation"]) == 0)
        #expect(boundary(["markdown", "citation", "chart", "file", "markdown"]) == 5)
        #expect(boundary(["plan", "agents", "command", "tests", "diff", "citation"]) == 5)
    }
}
