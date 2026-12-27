import Foundation
import Testing
@testable import AidesDesktop

struct ChatMarkdownStreamingTests {
    @Test func shortStreamsRenderImmediatelyAndReuseOnlyIndependentParagraphs() throws {
        let first = try #require(ChatMarkdownSnapshot.parseShort("One\n\nTw", previous: nil))
        let next = try #require(ChatMarkdownSnapshot.parseShort("One\n\nTwo", previous: first))
        #expect(content(next.document) == ["One", "Two"])
        #expect(next.prefixSections == 1)
        let list = try #require(ChatMarkdownSnapshot.parseShort("1. One\n\n2. Two", previous: next))
        #expect(list.prefixBytes == 0)
    }

    @Test func chunksDoNotCreateParagraphsOrCorruptTheLastFence() async throws {
        let paragraphs = (0..<51).map { "段落 \($0) " + String(repeating: "x", count: 80) }
        let start = paragraphs.joined(separator: "\n\n")
        var previous: ChatMarkdownSnapshot?
        for tail in ["", " 继续", " 继续\n另一行", "\n\n```swift\r\n\tlet x = 1\r\n",
                     "\n\n```swift\r\n\tlet x = 1\r\n```\n\n[link][ref]\n\n[ref]: https://example.org"] {
            let source = start + tail
            let result = await ChatMarkdownSnapshot.parse(source, streaming: true, previous: previous)
            let snapshot = try #require(result)
            #expect(snapshot.prefixSections >= 50)
            #expect(snapshot.prefixBytes > 4_096)
            #expect(content(snapshot.document) == content(ChatMarkdownDocument(source)))
            previous = snapshot
        }
        let final = try #require(previous)
        let completed = await ChatMarkdownSnapshot.parse(final.source, streaming: false, previous: final)
        #expect(completed?.prefixBytes == 0)
        #expect(completed.map { content($0.document) } == content(final.document))
    }

    @Test func incompleteCodeNeverBecomesActionableDuringFinalReplacement() throws {
        let original = "```swift\nlet x = 1"
        let frame = try #require(ChatMarkdownSnapshot.parseShort(original, previous: nil))
        let final = original + "2\n```"
        #expect(frame.canRender(for: final, streaming: true))
        #expect(!frame.canRender(for: final, streaming: false))
        #expect(!frame.canRender(for: "Other message", streaming: true))
        #expect(frame.canRender(for: original, streaming: false))
    }

    @Test func replacementDoesNotReuseAnOlderPrefixOfEqualLength() async throws {
        let first = await ChatMarkdownSnapshot.parse("Old\n\nText", streaming: true, previous: nil)
        let second = await ChatMarkdownSnapshot.parse("New\n\nText", streaming: true, previous: first)
        #expect(content(try #require(second).document) == ["New", "Text"])
    }

    private func content(_ document: ChatMarkdownDocument) -> [String] {
        document.sections.compactMap {
            guard case .block(let block) = $0 else { return nil }
            return String(block.text.characters)
        }
    }

    @Test func anchorCompensatesAboveButNeverFollowsGrowthBelow() {
        let first = UUID(), second = UUID()
        func rows(_ a: CGFloat, _ b: CGFloat) -> [ChatTimelineReadingAnchor.Row] {
            [.init(id: first, isSection: true, rect: .init(x: 0, y: 0, width: 240, height: a)),
             .init(id: second, isSection: true, rect: .init(x: 0, y: a, width: 240, height: b))]
        }
        var anchor = ChatTimelineReadingAnchor()
        anchor.offset = 124
        #expect(anchor.update(rows(110, 390), enabled: true, inset: 0) == nil)
        #expect(anchor.update(rows(110, 422), enabled: true, inset: 0) == nil)
        #expect(anchor.update(rows(160, 422), enabled: true, inset: 0) == 174)
        #expect(anchor.update(rows(130, 422), enabled: false, inset: 0) == nil)
        #expect(anchor.update([], enabled: true, inset: 0) == nil)
    }
}
