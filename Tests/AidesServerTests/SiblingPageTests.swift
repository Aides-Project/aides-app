import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension BindingAuditTests {
    @Test(arguments:[false,true], [false,true])
    func requestedSiblingPage(_ reverse: Bool, _ same: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,"Read both lists.",siblings:true,reversed:reverse,
                                            identical:same,titles:true)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let offers = turn.offers.filter { $0.op == "read_operation" }
        try #require(offers.count == 2)
        for op in offers {
            _ = try await turn.evaluate(page(op.handle,2),latest:live)
        }
        let checkpoint = try turn.evidence()
        let reads = try checkpoint.checked(for:turn.request).operations
        #expect(Set(reads.map(\.fingerprint)).count == 2)
        #expect(Set(reads.compactMap { $0.target?.position }) == ["loans","holds"])
        var resumed = seed
        try await resumed.restore(checkpoint,latest:live)
        let plan = try resumed.plan(.reply,model:f.model)
        let refs = plan.input.blocks.filter { $0.kind == .reference }
        #expect(refs.count == 2 && refs.allSatisfy { $0.text.contains("Wild Fern") && !$0.text.contains("Private-") })
        #expect((await live()).agentReceipts(claim.run.id).count == 2)
    }
}
