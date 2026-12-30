import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension BindingAuditTests {
    @Test(arguments:[1,2,3,5], ["Read three rows.", "查看完整表格。"])
    func repeatedFirstPage(_ count: Int, _ ask: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,ask,titles:true)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let first = try #require(turn.offers.first { $0.op == "read_operation" })
        _ = try await turn.evaluate(page(first.handle,1),latest:live)
        _ = try turn.prepareLookup(model:f.model)
        let next = try #require(turn.offers.first { $0.op == "read_operation" })
        let action = try await turn.evaluate(page(next.handle,count),latest:live)
        #expect(action.duplicateOnly == (count == 1))
        let checkpoint = try turn.evidence()
        let checks = try checkpoint.checked(for:turn.request).operations
        #expect(checks.count == (count == 1 ? 1 : 2))
        #expect((await live()).agentReceipts(claim.run.id).count == checks.count)
        var recovered = seed
        try await recovered.restore(checkpoint,latest:live)
        for var session in [turn,recovered] {
            let plan = try session.plan(.reply,model:f.model)
            let items = plan.input.blocks.filter { $0.kind == .reference }
            #expect(items.count == checks.count)
            for item in items {
                let result = try AppJSON.decoder().decode(CJ.self,from:Data(item.text.utf8))
                let returned = try #require(result["items"]?.arrayValue?.count)
                #expect(returned == 1 || returned == count)
                #expect(result["total"] == .int(5))
                #expect(result["partial"] == .bool(returned < 5))
            }
        }
    }
}
