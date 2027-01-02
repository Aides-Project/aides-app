import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension RecordBindingTests {
    @Test(arguments: [
        #"{"limit":0}"#, #"{"limit":501}"#, #"{"limit":"2"}"#, #"{}"#,
        #"{"limit":2,"filter":{"other":"North"}}"#,
        #"{"limit":1,"where":[{"field":"missing","op":"eq","value":1}]}"#,
        #"{"limit":1,"where":[]}"#, #"{"limit":1,"filter":{}}"#,
        #"{"limit":1,"fields":["title","note"]}"#, #"{"limit":1,"fields":["id"]}"#,
        #"{"limit":1,"fields":[]}"#, #"{"limit":1,"ids":[]}"#,
        #"{"limit":1,"ids":["Q74","Q74"]}"#, #"{"limit":1,"offset":9007199254740991}"#,
        #"{"limit":2,"offset":0.5}"#, #"{"limit":1,"offset":-1}"#,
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

    @Test func validEmptyPageBindsBothReceiptsWithoutRevealingEarlierRecords() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Two indexes.")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("Missing list proposal")
            return
        }
        let frame = try plan.input.reviewableText()
        #expect(!frame.contains("limit?:integer"))
        #expect(frame.components(separatedBy: "limit:integer").count >= 3)
        // The example must pass the actual envelope parser, including the
        // filter inside input and the result column outside it.
        let rules = plan.input.applicationInstructions
        let start = try #require(rules.range(of: #"{"requests":[{"op":"read_operation""#)?.lowerBound)
        let end = try #require(rules[start...].range(of: "}]}")?.upperBound)
        let example = try #require(Lookup.parse(String(rules[start..<end])).first)
        #expect(example.input?["limit"] == .int(1) && example.input?["filter"]?.objectValue?.count == 1)
        #expect(example.column != nil && example.input?["column"] == nil)
        let handles = turn.offers.filter { $0.op == "read_operation" }.map(\.handle)
        try #require(handles.count == 2)
        let requests = handles.map { #"{"op":"read_operation","handle":"\#($0)","input":{"limit":1,"offset":2}}"# }
        _ = try await turn.evaluate(#"{"requests":[\#(requests.joined(separator:","))]}"#, latest: live)
        let entries = try turn.plan(.reply, model: f.model).input.blocks.filter { $0.kind == .reference }
        try #require(entries.count == 2)
        for item in entries {
            let result = try AppJSON.decoder().decode(CJ.self, from: Data(item.text.utf8))
            #expect(result["applied"]?["offset"] == .int(2))
            #expect(result["applied"]?["limit"] == .int(1))
            #expect(result["total"] == .int(2) && result["partial"] == .bool(true))
            // The list has a title slot. An exhausted title projection
            // returns an empty item array, never a count-only substitute.
            #expect(result["items"] == .array([]) && result["count"] == nil)
        }
        let rows = await live().agentReceipts(claim.run.id)
        #expect(rows.count == 2)
        #expect(Set(rows.compactMap { $0.1["binding"]?.uuid }).count == 2)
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
