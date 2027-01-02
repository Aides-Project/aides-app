import AidesCore
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Diagnostic projection boundaries, independent of the current chat view.
struct ChatContextDocumentPageTests {
    private typealias Section = ContextDocumentView.Section
    private typealias Row = InspectedContextFrame.Section
    private let chat = Chat(title: "Atlas", role: .task)

    private func section(_ text: String?, sources: [AidesCore.SourceLocation] = [], originals: [Message] = [],
                         summary: Bool = false, loaded: Bool = true) -> Section {
        Section(id: "private-section-key", kind: .history, role: .assistant, sources: sources,
                text: text, originals: originals, summarized: summary, loaded: loaded)
    }

    private func conflict(_ sections: [Section], in thread: Chat, page: Int = 0, originals: Int? = nil) {
        let error = #expect(throws: Abort.self) {
            try ContextDocumentPages(sections, chat: thread, page: page, originals: originals)
        }
        #expect(error?.status.code == 409)
    }

    @Test func complexUnicodeSurvivesMoreThanTwoPagesExactly() throws {
        let mixed = String(repeating: "👩🏽‍⚕️桥e\u{301}語بِ\r\n", count: 1_600)
        let giant = "e" + String(repeating: "\u{301}", count: 18_000)
        try #require(giant.count == 1)
        for text in [mixed, giant, "桥 " + giant + " 👨‍👩‍👧‍👦"] {
            try #require(text.utf8.count > 2 * 16_384)
            let source = [section(text, loaded: false)]
            let first = try ContextDocumentPages(source, chat: chat, page: 0, originals: nil)
            try #require(first.count >= 3)
            var bytes = Data()
            for index in 0..<first.count {
                let page = try ContextDocumentPages(source, chat: chat, page: index, originals: nil)
                try #require(page.count == first.count && page.items.count == 1)
                let row = page.items[0]
                #expect(row.id == 0 && row.continued == (index > 0) && row.state == .available)
                let chunk = try #require(row.text)
                #expect(!chunk.isEmpty && chunk.utf8.count <= 16_384)
                if text == mixed {
                    // Ordinary emoji sequences and decomposed accents fit
                    // in a page and must not be broken across two pages.
                    let position = text.utf8.index(text.utf8.startIndex, offsetBy: bytes.count)
                    #expect(String.Index(position, within: text) != nil)
                }
                bytes.append(contentsOf: chunk.utf8)
            }
            #expect(bytes == Data(text.utf8))
            conflict(source, in: chat, page: first.count)
        }
    }

    @Test func independentByteAndRowBoundariesPreserveOrdinalsAndEmptyText() throws {
        let exact = String(repeating: "a", count: 16_384)
        let source = [section(exact), section("b")]
        let head = try ContextDocumentPages(source, chat: chat, page: 0, originals: nil)
        let tail = try ContextDocumentPages(source, chat: chat, page: 1, originals: nil)
        #expect(head.count == 2 && head.items.map(\.id) == [0] && head.items.first?.text == exact)
        #expect(tail.items.map(\.id) == [1] && tail.items.first?.continued == false)
        let many = (0..<100).map { section($0 == 48 ? "" : String($0)) }
        var rows = [Row]()
        for (index, size) in [48, 48, 4].enumerated() {
            let page = try ContextDocumentPages(many, chat: chat, page: index, originals: nil)
            #expect(page.count == 3 && page.items.count == size)
            rows.append(contentsOf: page.items)
        }
        #expect(rows.map(\.id) == Array(0..<100))
        #expect(rows.map(\.text) == many.map(\.text))
        #expect(rows.allSatisfy { $0.state == .retained && !$0.continued })
        conflict(many, in: chat, page: -1)
        conflict(many, in: chat, page: 3)
    }

    @Test func unavailableRowsDropMetadataAndSummaryOriginalsAreReadSeparately() throws {
        let user = Message("Route North", role: .user)
        let answer = Message("Arrive before noon", role: .assistant)
        var thread = chat
        thread.messages = [user, answer]
        let locator = AidesCore.SourceLocation(user.id, version: 93, position: "private-source-position")
        let hidden = section(nil, sources: [locator], originals: [user, answer], summary: true)
        let summary = section("Morning arrival", sources: [locator], originals: [user, answer], summary: true)
        let input = [hidden, summary]
        let main = try ContextDocumentPages(input, chat: thread, page: 0, originals: nil)
        #expect(main.items == [
            Row(id: 0, kind: .history, state: .unavailable, sentWhenUnavailable: true),
            Row(id: 1, kind: .history, state: .retained, role: .assistant, text: "Morning arrival",
                summarized: true, hasOriginals: true)
        ])
        let wire = String(decoding: try AppJSON.encoder().encode(main.items), as: UTF8.self)
        for hiddenValue in [locator.position, user.id.uuidString, answer.id.uuidString, user.text, answer.text,
                            "private-section-key", "sources", "locator", "digest"] {
            #expect(!wire.contains(hiddenValue))
        }
        let originals = try ContextDocumentPages(input, chat: thread, page: 0, originals: 1)
        #expect(originals.items == [
            Row(id: 0, kind: .history, state: .original, role: .user, messageID: user.id,
                date: user.createdAt, text: user.text),
            Row(id: 1, kind: .history, state: .original, role: .assistant, messageID: answer.id,
                date: answer.createdAt, text: answer.text)
        ])
        for index in [-1, 0, 2, Int.max] { conflict(input, in: thread, originals: index) }
        conflict(input, in: thread, page: 1, originals: 1)
        conflict([section("Not compressed", originals: [user])], in: thread, originals: 0)
        conflict([section("No sources", summary: true)], in: thread, originals: 0)
    }

    @Test func changedDuplicateOrPrivateOriginalInvalidatesTheEntireSelection() throws {
        let first = Message("First", role: .user)
        let next = Message("Café", role: .assistant)
        let summary = section("Two messages", originals: [first, next], summary: true)
        let variants: [[Message]] = [
            [], [next, next], [Message(next.text, role: .user, id: next.id)],
            [Message("Cafe\u{301}", role: .assistant, id: next.id)],
            [Message(next.text, role: .assistant, notificationKind: .reminder, id: next.id)],
            [next.displaying("Temporary", until: .distantPast)],
            [next.displaying(next.text, until: .distantFuture)]
        ]
        var thread = chat
        for variant in variants {
            thread.messages = [first] + variant
            conflict([summary], in: thread, originals: 0)
        }
        thread.messages = [first, next]
        let excerpt = section("Caf", sources: [AidesCore.SourceLocation(next.id)])
        let row = try #require(try ContextDocumentPages([excerpt], chat: thread, page: 0, originals: nil).items.first)
        #expect(row.text == "Caf" && row.messageID == nil && row.date == nil)
    }
}
