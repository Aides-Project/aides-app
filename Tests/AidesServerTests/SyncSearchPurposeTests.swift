import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct SyncSearchPurposeTests {
    private let rows: [String: CJ] = ["a": .string("library title extra words"), "b": .string("library title"),
                                      "c": .string("archive")]

    @Test(arguments: [true, false])
    func indexDeniedBeforeTextOrVectorAccess(_ denyRead: Bool) throws {
        let full = AutomationPurposeTests.grant()
        let denied = AutomationPurposeTests.grant([.vector, .display])
        var trace = [String]()
        do {
            _ = try SyncSearch.rank("library", limit: 2, rows: rows, read: denyRead ? denied : full,
                refresh: denyRead ? full : denied, text: { row in trace.append("text"); return row.stringValue },
                vectorize: { _ in trace.append("vector"); return [:] })
            Issue.record("An unapproved search reached the caller.")
        } catch ComponentAdapterError.denied {}
        #expect(trace.isEmpty)
    }

    @Test(arguments: [true, false])
    func noImplicitVectorOrModelUse(_ denyReadVector: Bool) throws {
        let lexical = AutomationPurposeTests.grant([.display, .index])
        let vector = AutomationPurposeTests.grant([.display, .index, .vector])
        var calls = [[String]]()
        func capture(_ tokens: [String]) -> SyncSearch.Vector {
            calls.append(tokens)
            return SyncSearch.vector(tokens)
        }
        let words = try SyncSearch.rank("library", limit: 2, rows: rows,
            read: denyReadVector ? lexical : vector, refresh: denyReadVector ? vector : lexical,
            text: { $0.stringValue }, vectorize: capture)
        #expect(calls.isEmpty)
        #expect(words == [rows["a"]!, rows["b"]!])
        let ranked = try SyncSearch.rank("library", limit: 2, rows: rows, read: vector, refresh: vector,
                                        text: { $0.stringValue }, vectorize: capture)
        #expect(ranked == [rows["b"]!, rows["a"]!])
        #expect(calls.count == 3 && calls.first == ["library"])
    }

    @Test func deadlinesCredentialsAndBounds() throws {
        let active = AutomationPurposeTests.grant()
        let expired = AutomationPurposeTests.grant(until: .distantPast)
        #expect(throws: ComponentAdapterError.denied) {
            try SyncSearch.rank("读书", limit: 2, rows: rows, read: active, refresh: expired, text: { $0.stringValue })
        }
        #expect(throws: ComponentAdapterError.denied) {
            try SyncSearch.rank("archive", limit: 2, rows: rows, read: active, refresh: active,
                                text: { _ in "archive password=synthetic" })
        }
        #expect(throws: ComponentAdapterError.limit) {
            try SyncSearch.rank("query", limit: 101, rows: rows, read: active, refresh: active, text: { $0.stringValue })
        }
        let result = try SyncSearch.rank("读书", limit: 1, rows: ["a": .string("读书笔记")],
                                         read: active, refresh: active, text: { $0.stringValue })
        #expect(result == [.string("读书笔记")])
    }
}
