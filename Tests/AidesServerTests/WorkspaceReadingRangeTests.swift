import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct WorkspaceReadingRangeTests {
    @Test func selectingTheSourceKeepsItsOpeningEvenAfterLaterReads() throws {
        let locator = WorkspaceSource(workspace: UUID(), area: UUID(), kind: .memory,
            id: UUID(), version: 1, fingerprint: "synthetic")
        var pages = TurnReadingPages()
        let part = String(repeating: "x", count: ReviewedInterval.messageBytes)
        let body = part + part + "end"
        func read(_ offset: Int) throws -> TurnReadingPages.Slice {
            try pages.open(body, source: locator, handle: "w1", key: "\(offset)",
                           offset: offset, window: 16_384, label: "Selected", keepOpening: true)
        }
        #expect(throws: LookupFailure.self) { try read(part.utf8.count) }
        let first = try read(0)
        let second = try read(part.utf8.count)
        #expect(first.page == second.page && first.shown != second.shown)
        let last = try read(part.utf8.count * 2)
        #expect(last.page == "end" && last.shown == part + "\n[…]\nend")
        #expect(last.partial && !pages.coversOriginal(locator.location))
        let again = try read(part.utf8.count)
        #expect(again.shown == part + part && again.partial)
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
        let chunks = (0..<8).map { i in
            "Marker \(i)" + String(repeating: "甲", count: 1362) + "xy"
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
                                       offset: offset, window: window, label: name)
            #expect(slice.page == chunks[index] && slice.partial)
            #expect(slice.shown == chunks[...index].suffix(window / 2 / size).joined())
            #expect(try cite(slice.label) == slice.shown)
            #expect(!pages.coversOriginal(locator.location))
            let item = ContextItem(kind: .reference, source: locator.location, scope: .chat(task),
                                   label: slice.label, text: slice.shown)
            #expect(pages.planningExcerpt(item)?.hasSuffix(chunks[index]) == true)
        }
        #expect(pages.hasFolded && !pages.permits(body.utf8.count, source: locator))
        let back = try pages.open(body, source: locator, handle: "w1", key: "key0",
                                  offset: 0, window: window, label: name)
        #expect(back.shown.hasPrefix(chunks[0] + "\n[…]\n") && back.shown.hasSuffix(chunks[7]))
        #expect(!back.shown.contains("Marker 2"))
        #expect(try cite(back.label) == back.shown)
        for wrong in ["excerpt · UTF-8 0..<0", "full text · UTF-8 0..<20", "excerpt · UTF-8 0..<9",
                      "excerpt · UTF-8 0..<25,12..<51", "excerpt · UTF-8 0..<\(body.utf8.count)"] {
            #expect(throws: (any Error).self) { try cite(name + " · " + wrong) }
        }
    }
}
