import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension BindingAuditTests {
    @Test(arguments:["Read just one row.", "Read both pages.", "继续。"])
    func fittedPageFollowsInstructionRevision(_ update: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Check the first page.",titles:true)
        let store = f.service.store
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let op = try #require(turn.offers.first { $0.op == "read_operation" })
        _ = try await turn.evaluate(page(op.handle,2),latest:{ await store.snapshot() })
        let before = try turn.plan(.reply,model:f.model)
        let fitted = try #require(before.fittedReads)
        try await f.sendFollowUp(to:claim,mode:.steer,update)
        let next = try turn.syncSteering(in:await store.snapshot())
        #expect(throws:ApprovalExpired.self) { try fitted.validate(next) }
        let after = try turn.plan(.reply,model:f.model)
        #expect(after.fittedReads == nil)
        #expect(!after.input.blocks.contains { $0.text.contains("Wild Fern") })
        #expect((await store.snapshot()).agentReceipts(claim.run.id).count == 1)
    }
}
