import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension BindingAuditTests {
    @Test(arguments:["For group X, use 900 rows. Otherwise use two.", "组甲先查 900 条，组乙查两条。"],
          [0,1,5,101,500,501,900])
    func fixedPageEnvelopeSurvivesMethodText(_ guide: String, _ size: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Check group X.",picked:true,titles:true,guideRule:guide)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        if (1...500).contains(size) {
            _ = try await turn.evaluate(page(handle,size),latest:live)
            var copy = seed
            try await copy.restore(turn.evidence(),latest:live)
            let plan = try copy.plan(.reply,model:f.model)
            let text = try #require(plan.input.blocks.first { $0.kind == .reference }?.text)
            #expect(text.contains("Orchid") && !text.contains("Private-"))
            #expect(text.contains("Wild Fern") == (size > 1))
            #expect((await live()).agentReceipts(claim.run.id).count == 1)
        } else {
            await #expect(throws:LookupFailure.self) { try await turn.evaluate(page(handle,size),latest:live) }
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        }
    }
}
