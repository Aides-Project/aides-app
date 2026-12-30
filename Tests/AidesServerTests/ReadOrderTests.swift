import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension RecordBindingTests {
    @Test(arguments: [
        #"{"limit":0}"#, #"{"limit":101}"#, #"{"limit":"2"}"#, #"{}"#,
        #"{"limit":2,"filter":{"other":"North"}}"#,
        #"{"limit":1,"where":[{"field":"missing","op":"eq","value":1}]}"#,
        #"{"limit":1,"where":[]}"#, #"{"limit":1,"filter":{}}"#,
        #"{"limit":1,"fields":["title","note"]}"#, #"{"limit":1,"fields":["id"]}"#,
        #"{"limit":1,"fields":[]}"#, #"{"limit":1,"ids":[]}"#,
        #"{"limit":1,"ids":["Q74","Q74"]}"#, #"{"limit":1,"offset":2}"#,
        #"{"limit":1,"revision":999}"#, #"{"limit":1,"unknown":true}"#
    ])
    func validateAllArgumentsBeforeFirstRead(_ invalid: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"取两组数据。")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let handles = turn.offers.filter { $0.op == "read_operation" }.map(\.handle)
        try #require(handles.count == 2)
        let first = #"{"op":"read_operation","handle":"\#(handles[0])","input":{"limit":1}}"#
        let second = #"{"op":"read_operation","handle":"\#(handles[1])","input":\#(invalid)}"#
        for batch in [[first,second],[second,first]] {
            let text = #"{"requests":[\#(batch.joined(separator:","))]}"#
            await #expect(throws:LookupFailure.self) { try await turn.evaluate(text,latest:live) }
            #expect(turn.reads == 0 && turn.fittedReads == nil)
        }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test func failedProposalCannotSupplyAnAlternative() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Read both tables.",only:"Studio")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let bad = #"{"action":"answer","text":"completed"}"#
        await #expect(throws:LookupFailure.self) { try await turn.evaluate(bad,latest:live) }
        try await turn.fallback(after:.invalidResponse,latest:live)
        #expect(turn.reads == 0 && turn.verifiedCount == 0 && turn.missingCount > 0)
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
    }
}
