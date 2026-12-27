import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ReplyCompositionTests {
    private func block(_ id: String, _ kind: String) -> MessageBlock {
        .init(id: id, kind: kind, fallback: id, artifact: kind == "gallery" ? .init(id: UUID(), revision: 1) : nil)
    }

    @Test func compositionKeepsHostGroupsAndProposalOrder() throws {
        let body = [block("a", "markdown"), block("b", "chart"), block("c", "citation"),
                    block("d", "canvas"), block("e", "table"), block("f", "file"), block("g", "citation")]
        let photos = [block("x", "gallery"), block("y", "gallery")]
        let cards = [block("h", "component"), block("i", "component")]
        let presentation = try #require(ReplyComposition.merge(body, photos: photos, cards: cards))
        #expect(presentation.blocks.map(\.id) == ["a", "b", "c", "x", "y", "d", "h", "i", "e", "f", "g"])
        #expect(presentation.blocks.compactMap(\.artifact) == photos.compactMap(\.artifact))
        #expect(ReplyComposition.merge(body, photos: [], cards: [])?.blocks == body)
    }

    @Test func invalidHostAdditionDoesNotHideAdjacentResults() throws {
        let body = [block("a", "markdown"), block("b", "chart")]
        let photos = [block("a", "gallery"), block("x", "gallery"), block("u", "command")]
        let cards = [block("b", "component"), block("i", "component")]
        let presentation = try #require(ReplyComposition.merge(body, photos: photos, cards: cards))
        #expect(presentation.blocks.map(\.id) == ["a", "b", "x"])
        let full = (0..<MessagePresentationLimits.maxBlocks).map { block("n-\($0)", "markdown") }
        #expect(ReplyComposition.merge(full, photos: photos, cards: cards)?.blocks == full)
    }

    @Test func transientFilesAndUnapprovedPhotosCannotEnterMixedPresentation() {
        var photo = ChatFileAttachment(name: "photo.jpg", image: Data([1]))
        func admitted(_ files: [ChatFileAttachment], local: Bool = true) -> Bool {
            let input = ModelContext(applicationInstructions: "Fixture",
                currentMessage: .init(role: .user, text: "Show a table."), attachments: files)
            var trace = ContextTrace()
            trace.restricted = true
            trace.attachmentLabels = files.map(\.name)
            return ContextPlan(purpose: .reply, input: input, trace: trace,
                               dependencies: .init(local: local)).includesOnlyReplyPhotos
        }
        #expect(!admitted([photo]))
        photo.keepSnapshot = true
        #expect(!admitted([photo]))
        photo.showImageInReply = true
        #expect(admitted([photo]))
        #expect(!admitted([photo], local: false))
        #expect(!admitted([photo, ChatFileAttachment(name: "notes.txt", text: "Transient")]))
    }
}
