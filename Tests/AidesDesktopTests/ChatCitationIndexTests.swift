import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

struct ChatCitationIndexTests {
    private func paragraph(_ id: String, _ text: String) -> MessageBlock {
        MessageBlock(id: id, kind: "markdown", fallback: text, text: text)
    }

    @Test func displayOrderDeduplicatesTheWholeLocatorAndRevokesOnlyTheMatchingEntry() throws {
        let doc = UUID()
        let first = ContextCitation(id: "R8", kind: .reference, location: .init(doc), label: "Log")
        let same = ContextCitation(id: "R9", kind: .reference, location: first.location, label: "Copy of log")
        let revision = ContextCitation(id: "R7", kind: .reference, location: .init(doc, version: 2), label: "Log")
        let passage = ContextCitation(id: "R2", kind: .reference, location: .init(doc, position: "L4–7 · 1"), label: "Log")
        let memory = ContextCitation(id: "R1", kind: .memory, location: first.location, label: "Context")
        var trace = ContextTrace()
        trace.sources = [memory, revision, passage, same, first]
        let summary = paragraph("src1:R8:opaque:summary", "Verified summary")
        let quote = paragraph("src1:R2:opaque:excerpt", "Verified quote")
        let alias = paragraph("src1:R9:opaque:summary", "Second sentence")
        let blocks = [summary, quote, alias]
        var index = ChatCitationIndex(.init(trace: trace, anchors: [summary.id: first.id, quote.id: passage.id,
                                                                    alias.id: same.id]), blocks: blocks)
        #expect(index.entries.map(\.id) == ["R8", "R2", "R7", "R1"])
        #expect(index.count == 3)
        #expect(index[summary]?.number == 1)
        #expect(index[alias]?.number == 1)
        #expect(index[quote]?.number == 2)
        #expect(index[quote]?.excerpt == "Verified quote")
        #expect(index.entries.last?.number == nil)
        let removed = try #require(index[summary])
        index.revoke(removed)
        #expect(index[summary] == nil && index[alias] == nil)
        #expect(index.withdrawn(summary) && !index.withdrawn(quote))
        #expect(index[quote]?.number == 2)
        #expect(index.entries.map(\.id) == ["R2", "R7", "R1"])
    }

    @Test func sourceHandleOrDisplayMarkupDoesNotEstablishSentenceProvenance() {
        let row = ContextCitation(id: "R7", kind: .reference, location: .init(UUID()), label: "Notes")
        let model = paragraph("src1:R7:opaque:b1", "See [R7](https://example.test)")
        let claim = paragraph("src1:R7:opaque:summary", "Claim")
        var trace = ContextTrace()
        trace.sources = [row]
        let blocks = [model, claim]
        let list = ChatCitationIndex(.init(trace: trace, anchors: [model.id: row.id]), blocks: blocks)
        #expect(list.count == 1)
        #expect(list[model] == nil && list[claim] == nil)
        trace.sources.append(row)
        let ambiguous = ChatCitationIndex(.init(trace: trace, anchors: [claim.id: row.id]), blocks: blocks)
        #expect(ambiguous.entries.isEmpty && ambiguous[claim] == nil)
    }

    @Test func locateOnlyOneExactQuotedLineInTheAuthorizedPassage() {
        let text = "Header\r\n>  灯塔 📚  \r\nBody"
        let hit = ChatSourceExcerpt(text: text, quote: "灯塔 📚")
        #expect(hit?.before == "Header")
        #expect(hit?.line == ">  灯塔 📚  ")
        #expect(hit?.after == "Body")
        #expect(ChatSourceExcerpt(text: text, quote: "灯塔") == nil)
        #expect(ChatSourceExcerpt(text: text + "\n> 灯塔 📚", quote: "灯塔 📚") == nil)
        #expect(ChatSourceExcerpt(text: "灯塔 📚", quote: "灯塔 📚") == nil)
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SELECTION_NATIVE"] == "1"))
    func nativeMarkerStaysAtWrappedTextEndOutsideTheSelection() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 260, height: 350),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var opened = 0
        let sentence = "这是窄窗的句末编号，正文中也有普通文本 [R1]。Here is the last line."
        let marker = ChatCitationMarker(number: 12, title: "Source 12") { opened += 1 }
        let block = paragraph("src1:R1:opaque:excerpt", sentence)
        let host = NSHostingView(rootView: ChatCitedParagraph(block: block).environment(\.chatCitationMarker, marker))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ node: NSView) -> SelectionTextView? {
            if let field = node as? SelectionTextView { return field }
            return node.subviews.compactMap(find).first
        }
        let field = try #require(find(host))
        let badge = try #require(field.citationBadge)
        #expect(field.string == sentence)
        #expect(!badge.isHidden && field.bounds.contains(badge.frame))
        #expect(badge.frame.minY > 0)
        #expect(field.hitTest(badge.convert(NSPoint(x: 4, y: 4), to: field.superview)) === badge)
        badge.performClick(nil)
        #expect(opened == 1)
    }
}
