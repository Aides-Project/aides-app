import AidesCore
import Testing
@testable import AidesServer

extension AgentScaleTests {
    // The model may choose a guide voluntarily. It cannot already know
    // that guide or its appendix when it proposes the load.
    @Test(arguments: ["direct", "combined", "automatic", "named", "pending"])
    func businessReadWaitsForTheChosenMethod(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let rule = mode == "pending" ? "Wait for my confirmation before reading. The previous count is void." :
            "Return the first three rows."
        try await install(2, enabled: 2, perPackage: 1, on: f, guidance: rule, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let named = mode == "named" || mode == "pending"
        let ask = named ? "Use the Reading guide. Inspect Catalog 0." : "Inspect Catalog 0."
        let claim = try await chat.submit(ask, peer: true)
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        guard case .request = try turn.prepareLookup(model: f.model) else {
            Issue.record("Expected the initial choice")
            return
        }
        let chosen = try #require(turn.catalog.operations.first { $0.component == "Catalog 0" })
        let other = try #require(turn.catalog.operations.first { $0.component == "Catalog 1" })
        func page(_ handle: String, _ size: Int) -> String {
            #"{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(size)}}"#
        }
        let read = page(chosen.handle, 3)
        if mode != "direct" {
            let method = try #require(turn.offers.first { $0.op == "load_skill" }?.handle)
            let load = #"{"op":"load_skill","handle":"\#(method)"}"#
            if mode == "combined" {
                let guess = page(chosen.handle, 8)
                for pair in [load + "," + guess, guess + "," + load] {
                    await #expect(throws: LookupFailure.self) {
                        try await turn.evaluate(#"{"requests":[\#(pair)]}"#, latest: latest)
                    }
                    #expect(turn.reads == 0 && (turn.items.first { $0.kind == .skill }) == nil)
                    #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
                }
                return
            }
            _ = try await turn.evaluate(#"{"requests":[\#(load)]}"#, latest: latest)
            guard case .request = try turn.prepareLookup(model: f.model) else {
                Issue.record("Expected the required reference")
                return
            }
            let handle = try #require(turn.offers.first { $0.op == "read_resource" }?.handle)
            #expect(turn.offers.count == 1)
            let appendix = #"{"op":"read_resource","handle":"\#(handle)"}"#
            await #expect(throws: LookupFailure.self) {
                try await turn.evaluate(#"{"requests":[\#(appendix),\#(read)]}"#, latest: latest)
            }
            try #require((await latest()).agentReceipts(claim.run.id).isEmpty)
            _ = try await turn.evaluate(#"{"requests":[\#(appendix)]}"#, latest: latest)
            let next = try turn.prepareLookup(model: f.model)
            if mode == "pending" {
                if case .missingPrerequisite = next {} else { Issue.record("Need confirmation before any read") }
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(#"{"requests":[\#(read)]}"#, latest: latest) }
                #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
                return
            }
            guard case .request = next else { Issue.record("Required method is now available"); return }
            #expect(!turn.offers.contains { $0.handle == other.handle })
            await #expect(throws: LookupFailure.self) {
                try await turn.evaluate(#"{"requests":[\#(page(other.handle, 3))]}"#, latest: latest)
            }
        }
        _ = try await turn.evaluate(#"{"requests":[\#(read)]}"#, latest: latest)
        let receipts = (await latest()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == chosen.binding.id)
        let reply = try turn.plan(.reply, model: f.model)
        let preview = try #require(receipts.first?.1["preview"]?.text)
        #expect(reply.input.blocks.contains { $0.text == preview })
    }
}
