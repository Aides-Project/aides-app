import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatGalleryReplyTests {
    @Test func oneAdjacentGroupUsesOnlyExplicitPositionsAndNeverMovesPhotos() throws {
        let images = [2, 3, 5].map { index in
            (index, MessageBlock(id: "snapshot-\(index)", kind: "gallery", fallback: "Image",
                                 artifact: .init(id: UUID(), revision: 1)))
        }
        let body = """
        Before
        ![skip](attachment:A1)
        ![first](attachment:A5)
        ![again](attachment:A5)
        ![next](attachment:A2)
        After
        ![link](https://example.invalid/image)
        """
        let group = try #require(ServerState.placingSnapshots(images, in: body))
        #expect(group.blocks.map(\.kind) == ["markdown", "gallery", "gallery", "gallery", "markdown"])
        #expect(group.blocks.compactMap(\.artifact) == images.compactMap { $0.1.artifact })
        #expect(group.blocks.first?.text == "Before\n![skip](attachment:A1)\n")
        #expect(group.blocks.last?.text?.hasSuffix("After\n![link](https://example.invalid/image)") == true)
        #expect(group.blocks.last?.text?.contains("attachment:") == false)

        for text in ["\n> ![skip](attachment:A3)", "~~~\n![skip](attachment:A2)\n~~~",
                     "![skip](attachment:A20)", "![a](file:///example)"] {
            let plain = try #require(ServerState.placingSnapshots(images, in: text))
            #expect(plain.blocks.first?.text == text)
            #expect(plain.blocks.dropFirst().map(\.id) == images.map { $0.1.id })
        }
        #expect(ServerState.placingSnapshots([], in: body) == nil)
        #expect(ServerState.placingSnapshots(images, in: String(repeating: "a", count: 131073)) == nil)
    }
}
