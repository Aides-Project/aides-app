import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension BindingAuditTests {
    @Test(arguments:[false,true], ["Use Layout guide.", "阅读全部方法再查看两个来源。"])
    func malformedAfterMethod(_ selected: Bool, _ ask: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed,claim) = try await prepare(f,ask,picked:selected,secondGuide:true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let failure = await #expect(throws: LookupFailure.self) { try await turn.evaluate("{",latest:latest) }
        try await turn.fallback(after:failure,latest:latest)
        #expect(turn.planningIncomplete)
        #expect(turn.reads == 0 && !turn.items.contains { $0.text.contains("Z-84") })
        #expect(turn.items.contains { $0.text.contains("V-76") } == selected)
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
    }
}
