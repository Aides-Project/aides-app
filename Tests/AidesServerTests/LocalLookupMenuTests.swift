#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Vapor

/// Real admission and menu construction. No inference or workspace read.
struct LocalLookupMenuTests {
    enum Mode: CaseIterable { case ordinary, lookup, messageOnly }

    @Test(arguments: Mode.allCases, ["Just say hello.", "Find the files and ask another assistant."])
    func ordinaryLocalTurnsOfferSearchUnlessRestrictedToThisMessage(_ mode: Mode, _ question: String) async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let sender = try await service.pair(code: service.host.createInvite(), name: "Synthetic")
            let model = ModelProfile(name: "Synthetic", kind: .mlx, endpoint: "", model: "local", downloadAvailable: true)
            let area = Area(name: "Studio", icon: .book, sortOrder: 0)
            let other = Area(name: "Other", icon: .book, sortOrder: 1)
            let chat = Chat(title: "Planning", role: .task, areaID: area.id)
            try await service.store.update { state in
                state.app.models = [model]
                state.app.areas = [area, other]
                state.app.chats = [chat]
                state.revise()
                let note = ContextNote(scope: .area(other.id), value: "Unrequested Z934")
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: sender.deviceID)
            }
            let initial = await service.store.snapshot()
            let route = try #require(ChatModelRoute(model, in: initial.app))
            var selection = TurnSelection(revision: initial.contextRevision ?? 0)
            selection.modelID = model.id
            selection.preferenceRevision = initial.app.settings.preferenceRevision
            selection.lookup = mode == .lookup
            if mode == .messageOnly { selection.messageOnly = true }
            let input = NewMessage(text: question, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: mode == .ordinary ? nil : selection, expectedRoute: route, requestID: UUID())
            let endpoint = mode == .ordinary ? "local-reply" : (mode == .lookup ? "messages" : "message-only")
            let payload = mode == .messageOnly ? try AppJSON.encoder().encode(input) :
                try AppJSON.encoder().encode(["explicitInput":input])
            let path = "/api/v1/chats/" + chat.id.uuidString + "/" + endpoint
            let response = try await WorkspaceSessionTests.send(app, .POST, path, token: sender.token, body: payload)
            try #require(response.status == .ok)
            let claim = try #require(try await service.store.claimQueuedReply())
            let state = await service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            #expect(!pin.permitsSubagents && pin.basis?.subagentVersion == nil)
            let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            let registry = ComponentRegistry(workspace: service.host.directory)
            var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                             model: model, registry: registry, base: base)
            let mayDiscover = mode != .messageOnly
            #expect(pin.basis?.defaultTools == mayDiscover)
            #expect(turn.needsLookup == mayDiscover)
            let plan = try turn.plan(turn.needsLookup ? .lookup : .reply, model: model)
            let text = try plan.input.reviewableText()
            #expect(text.contains("search_workspace(query)") == mayDiscover)
            #expect(plan.purpose == (mayDiscover ? .lookup : .reply))
            #expect(plan.trace.sources.allSatisfy { $0.kind != .memory && $0.kind != .reference })
            #expect(!text.contains("Unrequested Z934") && !text.contains("\"spawn\""))
            #expect(plan.input.currentMessage.text == question && state.context.calls.isEmpty)
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            try policy.validate(state)
            #expect(policy.subagent == nil)
        }
    }
}
#endif
