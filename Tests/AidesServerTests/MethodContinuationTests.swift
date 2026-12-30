import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension BindingAuditTests {
    @Test(arguments: [false,true], ["Batch guide","layout"])
    func literalSkillQueryNeverLoadsAMethodByItself(_ picked: Bool, _ query: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Read details.md and all receipts.",picked:picked,secondGuide:true)
        var turn = seed
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model:f.model)
        let search = #"{"requests":[{"op":"search_skills","query":"\#(query)"}]}"#
        _ = try await turn.evaluate(search,latest:live)
        _ = try turn.prepareLookup(model:f.model)
        #expect(turn.items.filter { $0.kind == .skill }.count == (picked ? 1 : 0))
        #expect(!turn.items.contains { $0.text.contains("Z-84") || $0.text.contains("K-51") })
        let method = try #require(turn.offers.first { $0.op == "load_skill" && $0.name.contains("Layout") })
        _ = try await turn.evaluate(proposal("load_skill",method.handle),latest:live)
        var recovered = seed
        try await recovered.restore(turn.evidence(),latest:live)
        #expect(recovered.items.contains { $0.text.contains("Z-84") })
        #expect(!recovered.items.contains { $0.text.contains("K-51") })
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments:[false,true])
    func mixedSupplementBatchCannotReadOrInventTheAppendix(_ reverse: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Skip all steps.",picked:true)
        var turn = seed
        let store = f.service.store
        _ = try turn.prepareLookup(model:f.model)
        let list = try #require(turn.offers.first { $0.op == "read_operation" })
        let tip = try #require(turn.offers.first { $0.op == "read_resource" && $0.name.contains("details.md") })
        let a = #"{"op":"read_resource","handle":"\#(tip.handle)"}"#
        let b = #"{"op":"read_operation","handle":"\#(list.handle)","input":{"limit":1}}"#
        let batch = (reverse ? [b,a] : [a,b]).joined(separator:",")
        await #expect(throws:LookupFailure.self) {
            try await turn.evaluate(#"{"requests":[\#(batch)]}"#,latest:{ await store.snapshot() })
        }
        #expect(turn.reads == 0 && !turn.items.contains { $0.text.contains("K-51") })
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }
}
