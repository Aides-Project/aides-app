import AidesCore
@testable import AidesServer
import Foundation
import Testing
import Vapor

struct CurrentContextPageTests {
    private typealias Slice = ChatCurrentContext
    private typealias Entry = CurrentChatDocument.Entry
    private let workspace = UUID(), chat = UUID(), model = UUID(), revision = UUID()

    private func make(_ index: Int, _ count: Int, _ sections: [Slice.Section]) -> Slice {
        Slice(workspaceID: workspace, chatID: chat, modelID: model, revision: revision,
              page: index, pageCount: count, sections: sections)
    }

    private func read(_ entries: [Entry]) throws -> [Slice] {
        let count = try CurrentContextPage(entries, at: 0).count
        return try (0..<count).map { index in
            let page = try CurrentContextPage(entries, at: index)
            #expect(page.count == count)
            #expect(page.sections.count <= CurrentContextPage.rows)
            #expect(page.sections.reduce(0) { $0 + $1.text.utf8.count } <= CurrentContextPage.bytes)
            let data = try AppJSON.encoder().encode(make(index, count, page.sections))
            #expect(data.count < 2 * 1024 * 1024)
            return try AppJSON.decoder().decode(Slice.self, from: data)
        }
    }

    @Test func joinsUnicodeWithoutNormalizingOrLosingDuplicateEntries() throws {
        let size = CurrentContextPage.bytes
        let giant = "e" + String(repeating: "\u{301}", count: size)
        let text = String(repeating: "a", count: size - 1) + "🪴\n\n    var key = \"北桥\"\r\n" +
            giant + "\nنهاية👩🏽‍💻"
        let entries: [Entry] = [.init(role: .user, text: text), .init(role: .assistant, text: "Same."),
                                .init(role: nil, text: "Same."), .init(role: nil, text: "Same.")]
        let pages = try read(entries)
        try #require(pages.count >= 4)
        #expect(pages[0].sections.first?.text.utf8.count == size - 1)
        #expect(pages[1].sections.first?.continued == true)
        let joined = try Slice.joined(pages)
        #expect(joined.count == entries.count)
        for (part, source) in zip(joined, entries) {
            #expect(part.text.utf8.elementsEqual(source.text.utf8))
            #expect(part.role == source.role && !part.continued)
        }
    }

    @Test func jsonEscapingAndManyShortMessagesStillFitTheTransport() throws {
        let rows = CurrentContextPage.rows
        let bytes = CurrentContextPage.bytes
        let item = String(repeating: "\u{0001}", count: bytes / rows)
        let entries = Array(repeating: Entry(role: .assistant, text: item), count: rows) +
            [Entry(role: .user, text: "End")]
        let pages = try read(entries)
        try #require(pages.count == 2)
        #expect(pages.first?.sections.count == rows)
        #expect(try Slice.joined(pages).last?.text == "End")
        let short = Array(repeating: Entry(role: nil, text: "a"), count: rows * 2 + 1)
        let batch = try read(short)
        #expect(batch.count == 3)
        #expect(try Slice.joined(batch).count == short.count)
        #expect(try Slice.joined(read([])).isEmpty)
        #expect(throws: Abort.self) { try CurrentContextPage(entries, at: 2) }
        #expect(throws: Abort.self) { try CurrentContextPage([], at: -1) }
        #expect(throws: Abort.self) { try CurrentContextPage([.init(role: .system, text: "hidden")], at: 0) }
    }

    @Test func aMissingMixedOrCorruptedSliceCannotYieldPartialText() throws {
        let a = make(0, 2, [.init(role: .user, text: "start")])
        let b = make(1, 2, [.init(role: .user, text: "end", continued: true)])
        #expect(try Slice.joined([a, b]).map(\.text) == ["startend"])
        let orphan = make(0, 1, b.sections)
        let wrong = make(1, 2, [.init(role: .assistant, text: "bad", continued: true)])
        let misplaced = make(1, 2, a.sections + b.sections)
        let hidden = make(0, 1, [.init(role: .system, text: "hidden")])
        let empty = make(1, 2, [])
        let broken: [[Slice]] = [[], [a], [b], [a, a], [a, b, b], [b, a], [a, empty],
                                 [orphan], [a, wrong], [a, misplaced], [hidden]]
        for parts in broken {
            #expect(throws: (any Error).self) { try Slice.joined(parts) }
        }
        let bytes = try AppJSON.encoder().encode(b)
        let object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        for key in ["format", "page", "pageCount", "workspaceID", "chatID", "modelID", "revision"] {
            var mutated = object
            if ["format", "page", "pageCount"].contains(key) { mutated[key] = -1 }
            else { mutated[key] = UUID().uuidString }
            let bad = try AppJSON.decoder().decode(Slice.self, from: JSONSerialization.data(withJSONObject: mutated))
            #expect(throws: (any Error).self) { try Slice.joined([a, bad]) }
        }
    }

    @Test func queryOnlyAcceptsAnExactModelAndOptionalRevisionBoundIndex() throws {
        let valid = "model=\(model)"
        let next = valid + "&revision=\(revision)&page="
        #expect(try CurrentContextQuery("model=none").model == nil)
        #expect(try CurrentContextQuery("model=none&revision=\(revision)&page=1").page == 1)
        #expect(try CurrentContextQuery(valid).revision == nil)
        #expect(try CurrentContextQuery(next + "0").revision == revision)
        #expect(try CurrentContextQuery(next + "123").page == 123)
        #expect(throws: Abort.self) { try CurrentContextQuery(nil) }
        for input in ["", "&", "model=None", "model=", "model=none&model=none", valid + "&", "page=0", valid + "&page=1", valid + "&task=\(UUID())",
                      valid + "&revision=\(revision)", valid + "&\(valid)", valid + "x", valid + "%00",
                      next, next + "-1", next + "+1", next + "01", next + "2&call=\(UUID())",
                      next + "0&page=2", next + String(repeating: "9", count: 32)] {
            #expect(throws: Abort.self) { try CurrentContextQuery(input) }
        }
    }
}
