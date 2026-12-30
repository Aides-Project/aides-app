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
    func everyAmendmentRetiresThePriorPage(_ change: PageAmendment) async throws {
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
        let stateBefore = await live()
        var selection = TurnSelection(revision: stateBefore.contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.approved = [try #require(stateBefore.bindings?.first { $0.kind == .connector }?.id)]
        selection.lookup = true
        let claim = try await chat.submit("Read at most two rows from Catalog 0.", selection: selection)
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
        let key = try #require(fitted.fittedReads?.reads.first?.fingerprint)
        let receipt = try #require((await live()).agentReceipts(claim.run.id).first?.1)
        try #require(receipt["actionKey"]?.text == key)
        // This fixture has no declared scalar field. The only shared
        // result is a count for the two rows actually read.
        let preview = try #require(receipt["preview"]?.text)
        let result = try ComponentJSONDocument.decode(Data(preview.utf8), path: "page")
        #expect(result["count"]?.intValue == 2 && result["total"]?.intValue == 3)
        #expect(result["items"] == nil && !wire.contains("RET-"))
        #expect(fitted.fittedReads?.sequence == 0)

        for update in change.updates { try await f.sendFollowUp(to: claim, mode: .steer, update) }
        let state = await live()
        let amended = try #require(state.context.requests[claim.run.id])
        let latest = try session.syncSteering(in: state)
        try #require(latest.entries.map(\.text) == change.updates)
        var restored = try await TurnSession(amended, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, recovering: true, componentStore: store, componentHost: f.service.host)
        try await restored.restore(saved, latest: live)
        // Rebuilding the same turn or restoring its checkpoint must agree.
        // The original receipt is bound to the prior instruction sequence.
        for var current in [session, restored] {
            let reply = try current.plan(.reply, model: f.model).incorporating(latest, model: f.model)
            let text = try reply.input.reviewableText()
            #expect(!text.contains("RET-") && !text.contains(preview))
            #expect(reply.fittedReads == nil && reply.input.userUpdates == change.updates)
            try DispatchPolicy(claim: claim, model: f.model, plan: reply, registry: chat.registry).validate(state)
            _ = try current.plan(.lookup, model: f.model)
            let active = try #require(current.offers.first { $0.op == "read_operation" })
            await #expect(throws: LookupFailure.self) {
                try await current.evaluate(read(active.handle, 2), latest: live)
            }
        }
        #expect((await live()).agentReceipts(claim.run.id).count == 1)

        #expect(throws: ApprovalExpired.self) { try fitted.incorporating(latest, model: f.model) }
    }
}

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
