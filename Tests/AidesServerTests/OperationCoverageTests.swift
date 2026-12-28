import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum PagePair: CaseIterable, Sendable {
        case identicalRequest, equalResults, distinctResults, separateBindings
    }

    @Test(arguments: PagePair.allCases)
    func fittedOperationCoverage(_ pair: PagePair) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let accounts = pair == .separateBindings ? 2 : 1
        try await install(accounts, enabled: accounts, perPackage: 1, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        try await store.update { state in
            for id in Array(state.components.datasets.keys) {
                state.components.datasets[id]?.records["rows"] = ["entry-G42", "entry-F35"].map {
                    .object(["id": .string($0)])
                }
            }
            state.revise()
        }
        let claim = try await chat.submit("Check the catalog and compare the results.", peer: true)
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        // A collection with two rows returns the same bytes for limits 2 and 3.
        // A repeated request must still produce only one effect and citation.
        for index in 0..<2 {
            _ = try turn.plan(.lookup, model: f.model)
            let title = "Catalog \(accounts == 2 ? index : 0) ·"
            let handle = try #require(turn.offers.first { $0.name.hasPrefix(title) }?.handle)
            let size = index == 0 ? 2 : pair == .equalResults ? 3 : pair == .distinctResults ? 1 : 2
            let cmd = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(size)}}]}"#
            let facts = try await turn.evaluate(cmd, latest: latest)
            #expect(facts.duplicateOnly == (index == 1 && pair == .identicalRequest))
            #expect(facts.gained == !facts.duplicateOnly)
        }
        let expected = pair == .identicalRequest ? 1 : 2
        let proof = try turn.evidence()
        let reads = try proof.checked(for: pin).operations.filter { $0.operation == .read_operation }
        let keys = Set(reads.map(\.fingerprint))
        #expect(keys.count == expected && turn.reads == expected)
        let live = await latest()
        let rows = live.agentReceipts(claim.run.id).map(\.1)
        #expect(rows.count == expected && Set(rows.compactMap { $0["actionKey"]?.text }) == keys)
        let results = rows.compactMap { $0["preview"]?.text }
        #expect(Set(results).count == (pair == .distinctResults ? 2 : 1))
        var plan = try turn.plan(.reply, model: f.model)
        func sources(_ plan: ContextPlan) -> [String] {
            plan.trace.sources.filter { $0.location.position.hasPrefix("operation/") }.map(\.id)
        }
        let citations = Set(sources(plan))
        let sent = plan.input.blocks.filter { citations.contains($0.citation) }
        #expect(citations.count == expected)
        #expect(sent.map(\.text).sorted() == results.sorted())
        #expect(plan.coverage.verified == expected && plan.coverage.missing == 0)
        let wire = try plan.input.reviewableText()
        #expect(!keys.contains { wire.contains($0) })
        try plan.dependencies.validate(pin, state: live, registry: chat.registry)

        // Restoration uses both original receipts, never a replacement read.
        var resumed = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await resumed.restore(proof, latest: latest)
        let recovered = try resumed.plan(.reply, model: f.model)
        #expect(sources(recovered) == sources(plan))
        #expect(recovered.input.blocks.filter { citations.contains($0.citation) }.map(\.text).sorted() == results.sorted())
        #expect((await latest()).agentReceipts(claim.run.id).count == expected)
        var stale = live
        for id in Array(stale.components.datasets.keys) { stale.components.datasets[id]?.revision += 1 }
        #expect(throws: (any Error).self) { try recovered.dependencies.validate(pin, state: stale, registry: chat.registry) }

        // Exercise the same retry as a narrower template, first retaining
        // exactly one result, then none. The issuer alone proves no coverage.
        for kept in (0..<expected).reversed() {
            while sources(plan).count > kept { try #require(try plan.trimOptional()) }
            #expect(sources(plan).count == kept)
            #expect(plan.coverage.verified == kept)
            #expect(plan.coverage.missing == expected - kept)
        }
    }
}
