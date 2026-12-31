#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DefaultAreaToolTests {
    enum Choice: CaseIterable { case none, lookupOff, approveA, messageOnly }

    /// Reuse the storage-only registry fixture. Its setup turn is cancelled
    /// before planning. None of its approvals belong to the tested turn.
    private func install(_ f: OperationFixture, manual: Bool) async throws -> (UUID, UUID, UUID) {
        let (_, setup) = try await RecordBindingTests().prepare(f, "Setup", paged: false)
        return try await f.service.store.update { state in
            _ = try state.cancelReply(setup.run.id)
            let harbor = try #require(state.installed?.values.first { $0.manifest.id == "harbor" })
            let studio = try #require(state.installed?.values.first { $0.manifest.id == "studio" })
            let a = try #require(state.bindings?.first { $0.component == harbor.storageKey })
            var b = try #require(state.bindings?.first { $0.component == studio.storageKey })
            b.manual = manual
            try state.bind(b)

            // A second valid binding of the same installation and operation,
            // with the same record ID but a distinct area and value.
            let area = Area(name: "Elsewhere", icon: .book, sortOrder: 1)
            state.app.areas.append(area)
            state.components.areaMembers?[area.id, default: []].append(studio.storageKey)
            let peer = ComponentBinding(area: area.id, component: studio.storageKey, kind: .connector, entry: b.entry)
            let schema = try #require(studio.definition(peer)?["datasets"]?.list.first)
            var data = ComponentDataset(area: area.id, name: "Badges", definition: schema, manager: studio.installation)
            data.records["cards"] = [
                .object(["id": .string("Q74"), "title": .string("North"), "note": .string("Other-area")])
            ]
            state.components.datasets[data.id] = data
            try state.bind(peer)
            state.components.settings[peer.id] = .object(["dataset": .id(data.id), "operations": .array([.string("browse")])])
            state.revise()
            return (a.id, b.id, peer.id)
        }
    }

    @Test(arguments: Choice.allCases, [false, true])
    func ordinaryRequestsCanChooseAnotherCurrentAreaBinding(_ choice: Choice, manual: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (a, b, foreign) = try await install(f, manual: manual)
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let before = await live()
        var selection = TurnSelection(revision: try #require(before.contextRevision))
        selection.modelID = f.model.id
        selection.preferenceRevision = before.app.settings.preferenceRevision
        selection.lookup = false
        if choice == .approveA { selection.approved = [a] }
        if choice == .messageOnly { selection.messageOnly = true }
        let input = NewMessage(inputPolicyVersion: AppState.currentInputPolicy, text: "Review these cards.", modelID: f.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice == .none ? nil : selection,
            expectedRoute: ChatModelRoute(f.model, in: before.app), requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let state = await live()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        #expect(basis.selectionPolicy == AppState.currentInputPolicy && basis.defaultTools == (choice != .messageOnly))
        #expect((pin.selection == nil) == (choice == .none))
        #expect(pin.selection?.lookup != true)
        #expect((pin.selection?.approved ?? []) == (choice == .approveA ? [a] : []))
        #expect(basis.operationGrants?[foreign.uuidString] == nil)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let seed = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        var turn = seed
        let markers = ["Studio-new", "Harbor-new", "Other-area"]
        var direct = seed
        let unassisted = try direct.plan(.reply, model: f.model)
        let body = try unassisted.input.reviewableText()
        #expect(unassisted.verifiedIDs.isEmpty && !markers.contains { body.contains($0) })
        #expect(!turn.catalog.operations.contains { $0.binding.id == foreign })
        let other = try #require(state.bindings?.first { $0.id == foreign })
        let otherKey = SourceLocation(foreign, version: other.version, position: "browse")
        #expect(throws: (any Error).self) { try turn.catalog.operation(otherKey) }
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        if choice == .messageOnly {
            #expect(!turn.needsLookup && turn.catalog.operations.isEmpty)
            #expect(throws: (any Error).self) { try turn.prepareLookup(model: f.model) }
            #expect((await live()).agentReceipts(claim.run.id).isEmpty)
            return
        }

        try #require(turn.needsLookup)
        guard case let .request(menu) = try turn.prepareLookup(model: f.model) else {
            Issue.record("No planner request for the admitted area bindings")
            return
        }
        let prompt = try menu.input.reviewableText()
        #expect(!markers.contains { prompt.contains($0) })
        #expect((await live()).agentReceipts(claim.run.id).isEmpty)
        let offers = turn.offers.filter { $0.op == "read_operation" }
        let target = try #require(turn.catalog.operations.first { $0.binding.id == b })
        #expect(target.binding.manual == manual)
        #expect(offers.contains { $0.name.contains("Harbor Index") })
        let handle = try #require(offers.first { $0.handle.hasPrefix(target.handle + "-") }?.handle)
        #expect(prompt.contains(handle))
        let request = RecordBindingTests().read(handle, #"{"ids":["Q74"]}"#, column: "note")
        _ = try await turn.evaluate(request, latest: live)

        let checked = await live()
        let receipts = checked.agentReceipts(claim.run.id)
        try #require(receipts.count == 1)
        let (receiptID, receipt) = receipts[0]
        #expect(receipt["binding"]?.uuid == b && receipt["status"] == .string("excerpt"))
        let preview = try #require(receipt["preview"]?.stringValue)
        #expect(receipt["resultDigest"]?.text == LocalImport.digest(Data(preview.utf8)))
        #expect(preview.contains("Studio-new"))
        #expect(!["North", "green", "Studio-old", "Harbor-new", "Other-area"].contains { preview.contains($0) })
        let proof = try turn.evidence()
        var replay = seed
        try await replay.restore(proof, latest: live)
        var policies = [DispatchPolicy]()
        for var checkedTurn in [turn, replay] {
            let reply = try checkedTurn.plan(.reply, model: f.model)
            #expect(reply.fittedReads?.reads.compactMap(\.target) == [target.location])
            #expect(reply.input.blocks.filter { $0.kind == .reference }.map(\.text) == [preview])
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: reply, registry: chat.registry)
            try policy.validate(checked)
            policies.append(policy)
        }
        for change in ["disable", "remove", "version", "receipt"] {
            var invalid = checked
            var binding = target.binding
            switch change {
            case "remove": invalid.bindings?.removeAll { $0.id == b }
            case "disable":
                binding.enabled = false
                try invalid.bind(binding)
            case "receipt": invalid.components.receipts.removeValue(forKey: receiptID)
            default: try invalid.bind(binding)
            }
            if change != "receipt" {
                for policy in policies {
                    #expect(throws: ApprovalExpired.self) { try policy.validate(invalid) }
                }
            }
            var retry = seed
            let stale = fixedState(invalid)
            await #expect(throws: (any Error).self) { try await retry.restore(proof, latest: stale) }
        }
        #expect((await live()).agentReceipts(claim.run.id).map(\.0) == [receiptID])
    }
}
#endif
