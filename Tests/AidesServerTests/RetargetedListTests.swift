import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension RecordBindingTests {
    @Test(arguments:["Use Studio instead.", "继续原样。", "The line ‘change source’ is quoted."], [false,true])
    func pairedListCorrection(_ update: String, _ recover: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Check Harbor Index.",only:"Harbor")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let op = try #require(turn.offers.first { $0.op == "read_operation" })
        _ = try await turn.evaluate(read(op.handle,#"{"limit":1}"#,column:"note"),latest:live)
        let proof = try turn.evidence()
        try await f.sendFollowUp(to:claim,mode:.steer,update)
        if recover {
            turn = seed
            try await turn.restore(proof,latest:live)
        } else {
            _ = try turn.syncSteering(in:await live())
        }
        #expect(turn.needsReplacementRead && turn.verifiedIDs.isEmpty)
        let plan = try turn.plan(.reply,model:f.model)
        #expect(!plan.input.blocks.contains { $0.text.contains("Harbor-old") })
        _ = try turn.prepareLookup(model:f.model)
        let menu = turn.offers.filter { $0.op == "read_operation" }
        #expect(menu.count == 2 && menu.first?.name.contains("Harbor") == true)
        #expect(menu.last?.name.contains("Studio") == true)
        await #expect(throws:LookupFailure.self) {
            try await turn.evaluate(read(op.handle,#"{"limit":1}"#,column:"note"), latest:live)
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)
    }
}
