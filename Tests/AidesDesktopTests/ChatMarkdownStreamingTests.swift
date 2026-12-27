import AppKit
import SwiftUI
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

@MainActor
private final class AnchorFixture: ObservableObject {
    @Published var position = ScrollPosition(idType: UUID.self)
    @Published var height: CGFloat = 110
    let chat = UUID()
    let rows = [UUID(), UUID(), UUID(), UUID()]
}

private struct AnchorTranscript: View {
    @ObservedObject var model: AnchorFixture
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(model.rows.indices, id: \.self) { index in
                    Color.gray.frame(height: index == 0 ? model.height : 260)
                        .chatReadingSection(index)
                        .chatSelectionGroup(model.rows[index])
                }
            }.coordinateSpace(name: ChatReadingSpace.transcript)
        }
        .contentMargins(.top, 40, for: .scrollContent)
        .scrollPosition($model.position)
        .chatReadingAnchor(chat: model.chat, position: $model.position, enabled: true, headerHeight: 40)
    }
}

extension ChatMarkdownStreamingTests {
    @MainActor
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TIMELINE_SCALE"] == "1"))
    func nativeResizeAboveTheReaderKeepsTheSameParagraphOffset() async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 280),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let model = AnchorFixture()
        let root = NSHostingView(rootView: AnchorTranscript(model: model))
        window.contentView = root
        func settle() async throws {
            for _ in 0..<6 {
                root.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        func scrollView(_ node: NSView) -> NSScrollView? {
            if let scroll = node as? NSScrollView { return scroll }
            return node.subviews.compactMap { scrollView($0) }.first
        }
        try await settle()
        let field = try #require(scrollView(root))
        model.position.scrollTo(y: 160)
        try await settle()
        let y = field.contentView.bounds.minY
        try #require(y > 110)
        model.height += 50
        try await settle()
        #expect(abs(field.contentView.bounds.minY - y - 50) < 1)
    }
}
