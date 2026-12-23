import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor struct InboxSourceReadsTests {
    private func page() throws -> ComponentPage {
        let raw = #"""
        {"title":"Writer","dataSources":[{"id":"localdrafts","operation":"localdrafts","input":{}},
            {"id":"identities","operation":"identities","input":{}},
            {"id":"filelist","operation":"filelist","input":{"resource":"attachments"}}],
         "layout":[{"type":"list","visibleWhen":"saved","source":"localdrafts"}]}
        """#
        return try ComponentPage(JSONDecoder().decode(ComponentJSON.self,from:Data(raw.utf8)))
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let timeout = ContinuousClock.now + .seconds(10)
        while !ready() && ContinuousClock.now < timeout { try await Task.sleep(for:.milliseconds(2)) }
        try #require(ready())
    }

    @Test func addingAndHidingControlsNeverReplaysOrResurrectsAnotherRead() async throws {
        let reads = InboxSourceReads()
        let page = try page()
        var requests = [String]()
        var late: CheckedContinuation<Void,Never>?
        var finished = false
        func show(_ ids: Set<String>) {
            reads.update(ids,page:page,invoke:{ source in
                requests.append(source.fieldID)
                let position = requests.count
                if position == 1 {
                    await withCheckedContinuation { late = $0 }
                    finished = true
                }
                return .object(["status":.string("ok"),"data":.object(["index":.number(Double(position))])])
            },revoke:{ Issue.record("No grant was revoked") })
        }
        show(["identities"])
        try await waitFor { late != nil }
        show(["identities","localdrafts"])
        try await waitFor { reads.data["localdrafts"] != nil }
        show(["localdrafts"])
        show(["localdrafts","identities"])
        try await waitFor { !reads.loading }
        late?.resume()
        try await waitFor { finished }
        #expect(requests == ["identities","localdrafts","identities"])
        #expect(reads.data["identities"]?["index"] == .number(3))
        show(["localdrafts"])
        #expect(reads.data.keys.sorted() == ["localdrafts"])
        reads.reset()
        #expect(reads.data.isEmpty && reads.failures.isEmpty && !reads.loading)
    }

    @Test func deniedReadNeverEnablesControlsOrReplaysUntilReopened() async throws {
        let reads = InboxSourceReads()
        let page = try page()
        var calls = [String]()
        var revoked = false
        func show(_ ids: Set<String>) {
            reads.update(ids,page:page,invoke:{ source in
                calls.append(source.fieldID)
                if source.fieldID == "filelist" { throw ServerError.response(status:404,message:"Gone") }
                let status = source.fieldID == "identities" ? "restricted" : "ok"
                return .object(["status":.string("ok"),"data":.object(["status":.string(status)])])
            },revoke:{ revoked = true; reads.reset() })
        }
        show(["localdrafts","identities"])
        try await waitFor { !reads.loading }
        #expect(reads.data.keys.sorted() == ["localdrafts"])
        #expect(reads.failures.keys.sorted() == ["identities"])
        show(["localdrafts","identities"])
        #expect(!reads.loading && calls.count == 2)
        show(["localdrafts"])
        #expect(reads.failures.isEmpty)
        show(["localdrafts","identities"])
        try await waitFor { !reads.loading }
        #expect(calls.count == 3)
        show(["localdrafts","filelist"])
        try await waitFor { revoked }
        #expect(reads.data.isEmpty && reads.failures.isEmpty && !reads.loading)
    }
}
