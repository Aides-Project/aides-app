import AidesCore
import Testing
@testable import AidesServer

extension AgentScaleTests {
    @Test(arguments: [
        ("Review the sample. Inspect Catalog 0.", "Catalog 0", true),
        ("Review the sample. Check Catalog 1.", "Catalog 1", true),
        ("Check Catalog 1.", "Catalog 1", true),
        ("Inspect Catalog 0. Inspect Catalog 1.", "Catalog 1", false)
    ])
    func directListBeforeOptionalMethod(_ question: String, _ target: String, _ single: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(2, enabled: 2, perPackage: 1, on: f,
                          guidance: "Wait for my confirmation before reading.", paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let claim = try await chat.submit(question, peer: true)
        let state = await latest()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var turn = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("An optional method alone must not impose its prerequisites")
            return
        }
        let chosen = try #require(turn.catalog.operations.first { $0.component == target })
        let other = try #require(turn.catalog.operations.first { $0.component != target })
        let handle = try #require(turn.offers.first { $0.handle.hasPrefix(chosen.handle + "-") }?.handle)
        let alternative = turn.offers.first { $0.handle.hasPrefix(other.handle + "-") }
        #expect((alternative == nil) == single)
        let offersGuide = turn.offers.contains { $0.op == "load_skill" }
        #expect(offersGuide == question.hasPrefix("Review the sample."))
        #expect(!turn.items.contains { $0.kind == .skill })
        func page(_ handle: String) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":2}}]}"#
        }
        if single {
            #expect(try !plan.input.reviewableText().contains(other.component))
            if !offersGuide {
                let query = #"{"requests":[{"op":"search_components","query":"*"},{"op":"search_operations","query":"*"}]}"#
                _ = try await turn.evaluate(query, latest: latest)
                guard case .request(let refreshed) = try turn.prepareLookup(model: f.model) else {
                    Issue.record("Directory search must preserve the requested read")
                    return
                }
                #expect(try !refreshed.input.reviewableText().contains(other.component))
                #expect(turn.offers.contains { $0.handle == handle })
                #expect(!turn.offers.contains { $0.name.contains(other.component) })
            }
            let wrong = alternative?.handle ?? (other.handle + String(handle.suffix(9)))
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(page(wrong), latest: latest) }
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        }
        _ = try await turn.evaluate(page(handle), latest: latest)
        let receipts = (await latest()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == chosen.binding.id)
    }

    // The model may choose a guide voluntarily. It cannot already know
    // that guide or its appendix when it proposes the load.
    @Test(arguments: ["direct", "combined", "automatic", "named", "pending", "bounded"])
    func businessReadWaitsForTheChosenMethod(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let rule = mode == "pending" ? "Wait for my confirmation before reading. The previous count is void." :
            "Respect the user's first-page limit."
        try await install(2, enabled: 2, perPackage: 1, on: f,
                          guidance: "Normally use eight records. The reference takes precedence.", paged: true, supplement: rule)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        let named = mode == "named" || mode == "pending"
        let ask = mode == "bounded" ? "Use the Reading guide. Inspect the first three rows of Catalog 0." :
            (named ? "Use the Reading guide. Inspect Catalog 0." : "Review the sample. Inspect Catalog 0.")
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
        func call(_ session: TurnSession, size: Int = 3) throws -> String {
            let handle = try #require(session.offers.first { $0.op == "read_operation" && $0.handle.hasPrefix(chosen.handle + "-") }?.handle)
            return page(handle, size)
        }
        if mode != "direct" {
            let method = try #require(turn.offers.first { $0.op == "load_skill" }?.handle)
            let load = #"{"op":"load_skill","handle":"\#(method)"}"#
            if mode == "combined" {
                let guess = try call(turn, size: 8)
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
            let stale = turn.offers.first { $0.op == "read_operation" }?.handle ?? chosen.handle
            let appendix = #"{"op":"read_resource","handle":"\#(handle)"}"#
            await #expect(throws: LookupFailure.self) {
                try await turn.evaluate(#"{"requests":[\#(appendix),\#(page(stale, 3))]}"#, latest: latest)
            }
            try #require((await latest()).agentReceipts(claim.run.id).isEmpty)
            _ = try await turn.evaluate(#"{"requests":[\#(appendix)]}"#, latest: latest)
            let next = try turn.prepareLookup(model: f.model)
            if mode == "pending" {
                if case .missingPrerequisite = next {
                    #expect(turn.readConstraint?.contains("confirm") == true)
                    #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
                    return
                }
                Issue.record("Need confirmation before any read")
                let read = try call(turn)
                await #expect(throws: LookupFailure.self) { try await turn.evaluate(#"{"requests":[\#(read)]}"#, latest: latest) }
                #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
                return
            }
            guard case .request = next else { Issue.record("Required method is now available"); return }
            let wrong = turn.offers.first { $0.handle.hasPrefix(other.handle + "-") }
            #expect(wrong == nil)
            let target = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
            let wrongHandle = wrong?.handle ?? (other.handle + String(target.suffix(9)))
            await #expect(throws: LookupFailure.self) {
                try await turn.evaluate(#"{"requests":[\#(page(wrongHandle, 3))]}"#, latest: latest)
            }
        }
        if mode == "bounded" {
            let over = try call(turn, size: 8)
            await #expect(throws: LookupFailure.self) { try await turn.evaluate(#"{"requests":[\#(over)]}"#, latest: latest) }
            #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
        }
        let read = try call(turn)
        _ = try await turn.evaluate(#"{"requests":[\#(read)]}"#, latest: latest)
        let receipts = (await latest()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == chosen.binding.id)
        let reply = try turn.plan(.reply, model: f.model)
        let preview = try #require(receipts.first?.1["preview"]?.text)
        #expect(reply.input.blocks.contains { $0.text == preview })
        if mode == "automatic" || mode == "named" {
            var recovery = try await TurnSession(pin, latest: latest, work: claim.run, model: f.model,
                registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
            try await recovery.restore(try turn.evidence(), latest: latest)
            let restored = try recovery.plan(.reply, model: f.model)
            #expect(restored.input.blocks.contains { $0.text == preview })
            #expect((await latest()).agentReceipts(claim.run.id).count == 1)
        }
    }
}
