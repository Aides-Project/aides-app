import Foundation
import Testing
import AidesCore

struct ProjectEditDraftsTests {
    private func block(_ id: String, kind: String = "code", text: String = "First\r\n") -> MessageBlock {
        .init(id: id, kind: kind, fallback: "Proposed content", text: text)
    }

    @Test func onlyCompleteOrderedBlocksPopulateTheOptionalPicker() throws {
        let first = block("draft.1")
        let second = block("draft.2", text: "第二份\n")
        let reply = Message("Proposals", role: .assistant, presentation: .init(blocks: [first, second]))
        let stored = try AppJSON.decoder().decode(Message.self, from: AppJSON.encoder().encode(reply))
        #expect(ProjectEditDrafts.texts(reply: stored) == ["First\r\n", "第二份\n"])
        #expect(ProjectEditDrafts.texts(reply: reply.displaying("Private", until: .distantFuture)).isEmpty)
        let plain = Message("Suggest file changes: draft.1\n```\nFirst\n```", role: .assistant)
        #expect(ProjectEditDrafts.texts(reply: plain).isEmpty)
        let newer = Message("Proposals", role: .assistant, presentation: .init(revision: 2, blocks: [first]))
        #expect(ProjectEditDrafts.texts(reply: newer).isEmpty)
        let artifact = MessageBlock(id: "draft.2", kind: "code", fallback: "file", text: "Second",
                                    artifact: .init(id: UUID(), revision: 1))
        for blocks in [[block("b1")], [second], [second, first], [first, block("draft.3")],
                       [first, block("draft.2", kind: "markdown")], [first, artifact],
                       [first, block("draft.2", text: " ")], [first, block("draft.2", text: "a\u{202e}b")],
                       (1...17).map { block("draft.\($0)") }] {
            let message = Message("Proposals", role: .assistant, presentation: .init(blocks: blocks))
            #expect(ProjectEditDrafts.texts(reply: message).isEmpty)
        }
    }
}
