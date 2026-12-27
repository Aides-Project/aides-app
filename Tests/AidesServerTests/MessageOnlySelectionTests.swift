import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import Vapor

struct MessageOnlySelectionTests {
    // Exercise the wire format even against a build predating this capability.
    private func submission(_ state: ServerState, model: ModelProfile, text: String) throws -> NewMessage {
        let route = try #require(ChatModelRoute(model, in: state.app))
        var choice = TurnSelection(revision: try #require(state.contextRevision))
        choice.modelID = model.id
        choice.connectionID = route.connectionID
        choice.credentialRevision = route.credentialRevision
        choice.preferenceRevision = state.app.settings.preferenceRevision
        var fields = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(choice)) as? [String: Any])
        fields["messageOnly"] = true
        let selection = try AppJSON.decoder().decode(TurnSelection.self, from: JSONSerialization.data(withJSONObject: fields))
        return NewMessage(text: text, modelID: model.id, approveCloud: !model.kind.isLocal, cloudPreferenceRevision: nil,
                          computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                          selection: selection, expectedRoute: route, requestID: UUID())
    }

    @Test(arguments: ["请查阅所有资料和记忆。给我会议代号。", "Which files were changed?", "Read the file agenda.txt on this Mac."])
    func frozenAcrossRestart(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let previous = ContinuityConversation(fixture: f)
        try await previous.reply("会议代号是 RX93。", answer: "YC30")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "会议代号", value: "会议代号为 DF38。")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            state.app.settings.preference = "Use NB94."
            state.app.settings.preferenceRevision += 1
            state.revise()
        }
        let input = try submission(await f.service.store.snapshot(), model: f.model, text: question)
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        let service = try await AidesService(host: f.service.host)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        #expect(basis.lookupScope == .messageOnly && basis.recall == .excluded)
        #expect(basis.notes.isEmpty && basis.workspaceRead == nil && basis.operationGrants == nil)
        #expect(basis.documents.isEmpty && basis.bindings.isEmpty && !state.automaticAllowed(for: pin))
        #expect(pin.deviceTurn?.action == nil && pin.deviceTurn?.target == nil)
        #expect(state.editInquiryLanguage(claim.run) == nil)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: previous.registry, base: base)
        #expect(!session.needsLookup)
        #expect(throws: (any Error).self) { try session.plan(.lookup, model: f.model) }
        let plan = try session.plan(.reply, model: f.model)
        let sent = try plan.input.reviewableText()
        #expect(plan.input.currentMessage.text == question && plan.input.preference == nil)
        #expect(plan.input.history.isEmpty && plan.input.blocks.isEmpty && plan.trace.sources.isEmpty)
        #expect(!sent.contains("RX93") && !sent.contains("YC30") && !sent.contains("DF38") && !sent.contains("NB94"))
        #expect(sent.contains("Only the host controls access"))
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: previous.registry, useLoop: true).run()
        #expect(result == .completed)
        let completed = await service.store.snapshot()
        #expect(completed.context.traces[claim.run.id]?.calls == 1)
        #expect(completed.context.traces[claim.run.id]?.sources.isEmpty == true)
        #expect(completed.context.notes[claim.run.id] == nil)
        var next = try submission(completed, model: f.model, text: "Discuss the event.")
        next.selection = nil
        _ = try await service.message(in: f.chat.id, input: next, deviceID: f.owner)
        let ordinary = try #require(try await service.store.claimQueuedReply())
        let current = await service.store.snapshot()
        #expect(current.context.requests[ordinary.run.id]?.basis?.isolated == false)
        let restored = try ChatContextPreparation.prepare(work: ordinary.run, model: f.model, snapshot: current)
        #expect(restored.preference != nil)
    }
}
