import AidesCore
import Foundation
import Testing
@testable import AidesServer

extension AgentScaleTests {
    enum PageAmendment: CaseIterable, Sendable {
        case format, unchanged, wider, narrower, narrowerThenWider

        var updates: [String] {
            let one = "Read at most one row from Catalog 0."
            let three = "Read at most three rows from Catalog 0."
            switch self {
            case .format: return ["Format the answer in one row."]
            case .unchanged: return ["Read at most two rows from Catalog 0."]
            case .wider: return [three]
            case .narrower: return [one]
            case .narrowerThenWider: return [one, three]
            }
        }
    }

    @Test(arguments: PageAmendment.allCases)
    func fittedPageFollowsEffectiveLimit(_ change: PageAmendment) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await install(1, enabled: 1, perPackage: 1, on: f, paged: true)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        try await store.update { state in
            let pack = try #require(state.installed?.values.first { $0.manifest.id == "synthetic0" })
            let binding = try #require(state.bindings?.first { $0.component == pack.storageKey })
            let id = try #require(state.components.settings[binding.id]?["dataset"]?.uuid)
            state.components.datasets[id]?.records["rows"] = ["RET-11", "RET-22", "RET-33"].map {
                .object(["id": .string($0)])
            }
            state.revise()
        }
        let claim = try await chat.submit("Read at most two rows from Catalog 0.")
        let initial = await live()
        let pin = try #require(initial.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var session = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        func read(_ handle: String, _ count: Int) -> String {
            #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(count)}}]}"#
        }
        _ = try session.plan(.lookup, model: f.model)
        let offer = try #require(session.offers.first { $0.op == "read_operation" })
        _ = try await session.evaluate(read(offer.handle, 2), latest: live)
        let saved = try session.evidence()
        let fitted = try session.plan(.reply, model: f.model)
        let wire = try fitted.input.reviewableText()
        try #require(wire.contains("RET-11") && wire.contains("RET-22") && !wire.contains("RET-33"))
        let key = try #require(fitted.fittedReads?.reads.first?.fingerprint)
        try #require((await live()).agentReceipts(claim.run.id).first?.1["actionKey"]?.text == key)

        for update in change.updates { try await f.sendFollowUp(to: claim, mode: .steer, update) }
        let state = await live()
        let amended = try #require(state.context.requests[claim.run.id])
        let latest = try session.syncSteering(in: state)
        try #require(latest.entries.map(\.text) == change.updates)
        var restored = try await TurnSession(amended, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await restored.restore(saved, latest: live)
        let keep = change != .narrower && change != .narrowerThenWider

        // Rebuilding the same turn or restoring its checkpoint must agree.
        // No later update can raise the original ceiling or revive a withdrawn page.
        for var current in [session, restored] {
            let reply = try current.plan(.reply, model: f.model).incorporating(latest, model: f.model)
            let text = try reply.input.reviewableText()
            #expect(text.contains("RET-11") == keep && text.contains("RET-22") == keep)
            #expect(!text.contains("RET-33"))
            #expect(reply.fittedReads?.reads.first?.fingerprint == (keep ? key : nil))
            try DispatchPolicy(claim: claim, model: f.model, plan: reply, registry: chat.registry).validate(state)
            _ = try current.plan(.lookup, model: f.model)
            let active = try #require(current.offers.first { $0.op == "read_operation" })
            await #expect(throws: LookupFailure.self) {
                try await current.evaluate(read(active.handle, keep ? 3 : 2), latest: live)
            }
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)

        // The pre-fitted answer must apply the same intersection to the same receipt.
        if keep {
            let amendedPlan = try fitted.incorporating(latest, model: f.model)
            #expect(try amendedPlan.input.reviewableText().contains("RET-22"))
            try DispatchPolicy(claim: claim, model: f.model, plan: amendedPlan, registry: chat.registry).validate(state)
        } else {
            #expect(throws: ApprovalExpired.self) { try fitted.incorporating(latest, model: f.model) }
        }
    }
}
