import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceReadingRangeTests {
    private func fit(_ slice: TurnReadingPages.Slice, pages: TurnReadingPages,
                     locator: WorkspaceSource, window: Int, pinned: Bool = false) throws -> ContextBlock {
        var model = ModelProfile(name: "Synthetic", kind: .mock, endpoint: "", model: "sample")
        model.contextLength = window
        let budget = ContextBudget(model: model, purpose: .reply)
        let input = ModelContext(applicationInstructions: "Verify", currentMessage: .init(role: .user, text: "Read"))
        var trace = ContextTrace()
        trace.sources = [.init(id: "R1", kind: .reference, location: locator.location, label: slice.label)]
        let block = ContextBlock(.reference, citation: "R1", label: slice.label, text: slice.shown)
        let scores = pinned ? [:] : ["R1": 51]
        let result = try pages.fitReply([block], scores: scores, trace: &trace, budget: budget) { candidates in
            try budget.fit(input, blocks: candidates, scores: scores, readOrder: ["R1": 1])
        }
        let shown = try #require(result.blocks.first)
        #expect(budget.accommodates(result))
        #expect(shown.label == trace.sources.first?.label)
        #expect((shown.text != slice.shown) == !trace.omissions.isEmpty)
        return shown
    }

    @Test func selectingTheSourceKeepsItsOpeningEvenAfterLaterReads() throws {
        let locator = WorkspaceSource(workspace: UUID(), area: UUID(), kind: .memory,
            id: UUID(), version: 1, fingerprint: "synthetic")
        var pages = TurnReadingPages()
        let part = String(repeating: "x", count: ReviewedInterval.messageBytes)
        let body = part + part + "end"
        func read(_ offset: Int) throws -> TurnReadingPages.Slice {
            try pages.open(body, source: locator, handle: "w1", key: "\(offset)",
                           offset: offset, label: "Selected")
        }
        #expect(throws: LookupFailure.self) { try read(part.utf8.count) }
        let first = try read(0)
        let second = try read(part.utf8.count)
        #expect(first.page == second.page && first.shown != second.shown)
        let last = try read(part.utf8.count * 2)
        #expect(last.page == "end" && last.shown == body)
        #expect(!last.partial && pages.coversOriginal(locator.location))
        let small = try fit(last, pages: pages, locator: locator, window: 4096, pinned: true)
        #expect(small.text == part + "\n[…]\nend")
        #expect(try fit(last, pages: pages, locator: locator, window: 16_384, pinned: true).text == body)
        let again = try read(part.utf8.count)
        #expect(again.shown == body && !again.partial)
        let other = WorkspaceSource(workspace: locator.workspace, area: locator.area, kind: .memory,
            id: locator.id, version: 2, fingerprint: "synthetic")
        #expect(!pages.permits(part.utf8.count, source: other))
    }

    @Test(arguments: [16_384, 32_768])
    func foldedPagesReopenOnlyTheRecordedBytes(_ window: Int) throws {
        let locator = WorkspaceSource(workspace: UUID(), area: nil, chat: UUID(), kind: .message,
            id: UUID(), version: 12, position: "assistant", fingerprint: "synthetic")
        var pages = TurnReadingPages()
        let size = ReviewedInterval.messageBytes
        let chunks = (0..<14).map { i in
            "Marker \(i)" + String(repeating: "甲", count: 1362) + (i < 10 ? "xy" : "x")
        }
        try #require(chunks.allSatisfy { $0.utf8.count == size })
        let body = chunks.joined()
        let task = UUID()
        let name = "Example · UTF-8 display"
        func cite(_ label: String) throws -> String {
            var state = ServerState()
            var trace = ContextTrace()
            trace.sources = [.init(id: "R1", kind: .reference, location: locator.location, label: label)]
            state.context.traces[task] = trace
            return try state.receivedOrdinaryPage(task: task, key: "R1", original: body)
        }
        for index in chunks.indices {
            let offset = index * size
            #expect(!pages.permits(offset + size, source: locator))
            let slice = try pages.open(body, source: locator, handle: "w1", key: "key\(index)",
                                       offset: offset, label: name)
            #expect(slice.page == chunks[index] && slice.partial == (index < chunks.count - 1))
            #expect(slice.shown == chunks[...index].joined())
            #expect(try cite(slice.label) == slice.shown)
            let shown = try fit(slice, pages: pages, locator: locator, window: window)
            #expect(try cite(shown.label) == shown.text)
            #expect(shown.text.hasSuffix(chunks[index]))
            #expect(pages.coversOriginal(locator.location) == (index == chunks.count - 1))
            let item = ContextItem(kind: .reference, source: locator.location, scope: .chat(task),
                                   label: slice.label, text: slice.shown)
            #expect(try pages.planningExcerpts(item)?.last?.hasSuffix(chunks[index]) == true)
        }
        #expect(!pages.permits(body.utf8.count, source: locator))
        let reread = try pages.open(body, source: locator, handle: "w1", key: "key0", offset: 0, label: name)
        let back = try fit(reread, pages: pages, locator: locator, window: window)
        #expect(back.text.hasPrefix(chunks[0] + "\n[…]\n") && back.text.hasSuffix(chunks[13]))
        #expect(!back.text.contains("Marker 2"))
        #expect(try cite(back.label) == back.text)
        for wrong in ["excerpt · UTF-8 0..<0", "full text · UTF-8 0..<20", "excerpt · UTF-8 0..<9",
                      "excerpt · UTF-8 0..<25,12..<51", "excerpt · UTF-8 0..<\(body.utf8.count)"] {
            #expect(throws: (any Error).self) { try cite(name + " · " + wrong) }
        }
    }
}
