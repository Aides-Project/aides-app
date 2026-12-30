import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct PreviousAnswerBoundaryTests {
    @Test(arguments: [
        "Just the name from your previous answer.", "Only read your previous answer.",
        "只要你上轮给的代号。", "只许读取上一条助手原文。", "Give me both suggestions."
    ])
    func thePromptDoesNotSelectTheAdjacentPair(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let earlier = try await chat.reply("Name the bridge.", answer: "Far Shore")
        let prior = try await chat.reply("Name the mural.", answer: "Coral")
        let draft = try FixtureSourceChoice.ordinary.submission(question,
            state: await f.service.store.snapshot(), model: f.model)
        _ = try await f.service.message(in: f.chat.id, input: draft, deviceID: f.peer)
        let reopened = try await AidesService(host: f.service.host)
        let claim = try #require(try await reopened.store.claimQueuedReply())
        let live = await reopened.store.snapshot()
        let input = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: live)
        let pin = try #require(live.context.requests[claim.run.id])
        var session = try await TurnSession(pin, latest: fixedState(live), work: claim.run, model: f.model,
                                            registry: chat.registry, base: input)
        let plan = try session.plan(.reply, model: f.model)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(live)
        let ids = [earlier.claim.origin, earlier.claim.run.id, prior.claim.origin, prior.claim.run.id]
        #expect(plan.input.history.compactMap(\.sourceMessageID) == ids)
        #expect(plan.input.history.map(\.text) == ["Name the bridge.", "Far Shore", "Name the mural.", "Coral"])
        #expect(plan.input.currentMessage.text == question)
        #expect(plan.input.attachments.isEmpty && plan.input.excerpts.isEmpty && plan.trace.sources.isEmpty)
        #expect(pin.selection == nil && !claim.run.approvedCloud)
        try await reopened.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(prior.claim.origin, true)), device: f.owner)
        }
        let removed = await reopened.store.snapshot()
        #expect(throws: (any Error).self) { try policy.validate(removed) }
        let rebuilt = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: removed)
        #expect(!rebuilt.history.contains { $0.sourceMessageID == prior.claim.origin || $0.sourceMessageID == prior.claim.run.id })
        try await reopened.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(prior.claim.origin, false)), device: f.owner)
        }
        // Restoring visibility is a later grant. It cannot repair this plan.
        let restored = await reopened.store.snapshot()
        #expect(throws: (any Error).self) { try policy.validate(restored) }
    }

    /// A real signed selection is exact even when another pair has the
    /// same answer, the question asks for more, or the queue is reopened.
    @Test(arguments: ["只要你上轮给的代号。", "Read every message in the conversation."], [16_384, 32_768])
    func reviewedPairKeepsItsIdentityAndCanBeRevoked(_ question: String, _ window: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path])
        let service = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":\#(window)"# }
        let owner = try await service.pair(code: host.createInvite(), name: "Host").deviceID
        let peer = try await service.pair(code: host.createInvite(), name: "Peer").deviceID
        let model = try await SubscriptionBudgetTests.authorize(service, device: owner)
        let connection = try #require(model.connectionID)
        let app = try await service.enableCloudConnection(connection, deviceID: owner)
        let route = try #require(ChatModelRoute(model, in: app))
        let created = try await service.createChat(
            .init(title: "Study", role: .task, projectID: nil, areaID: nil, id: nil), deviceID: owner)
        let id = try #require(created.chats.first?.id)
        try await SubscriptionHistoryReplayTests.seed([["Name the bridge XY319.", "Coral"], ["Name the mural.", "Coral"]],
            in: service, chat: id, owner: owner, route: route, model: model)
        let prior = await service.store.snapshot()
        let chat = try #require(prior.app.chats.first { $0.id == id })
        let range = try #require(ReviewedInterval(chat: chat, messages: chat.messages.suffix(2), route: route))
        var options = OptionsRequest(chat)
        options.reviewInterval = range
        var choice = TurnSelection(revision: try #require(prior.contextRevision))
        choice.modelID = model.id
        choice.connectionID = connection
        choice.credentialRevision = route.credentialRevision
        choice.reviewedInterval = range
        choice.workspaceSources = try prior.reviewInterval(options, device: peer)
        try #require(choice.validIntervalPicks)
        var wrong = choice
        wrong.reviewedInterval = ReviewedInterval(chat: chat, messages: chat.messages.prefix(2), route: route)
        #expect(throws: (any Error).self) { try prior.validateSelection(wrong, chat: chat, model: model) }
        let draft = NewMessage(text: question, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: choice, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: id, input: draft, deviceID: peer)
        let reopened = try await SubscriptionBudgetTests.subscriptionHost(host) { #","context_window":\#(window)"# }
        let claim = try #require(try await reopened.store.claimQueuedReply())
        let state = await reopened.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.selection?.workspaceSources == choice.workspaceSources)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        let registry = ComponentRegistry(workspace: host.directory)
        var turn = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: model,
                                         registry: registry, base: base)
        #expect(!turn.needsLookup)
        let plan = try turn.plan(.reply, model: model)
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        try policy.validate(state)
        #expect(plan.input.history.isEmpty && plan.input.currentMessage.text == question)
        #expect(plan.input.blocks.filter { $0.kind == .reference }.map(\.text) == ["Name the mural.", "Coral"])
        #expect(try !plan.input.reviewableText().contains("XY319"))
        let index = try #require(state.app.chats.firstIndex { $0.id == id })
        for replacement in [Message("Coral", role: .assistant), Message("Indigo", role: .assistant, id: range.ids[1])] {
            var changed = state
            changed.app.chats[index].messages[3] = replacement
            #expect(throws: (any Error).self) { try policy.validate(changed) }
        }
        var blocked = state
        try blocked.editMemory(.init(blocked.memorySettings.revision, .exclude(range.ids[0], true)), device: owner)
        #expect(throws: (any Error).self) { try policy.validate(blocked) }
        let note = ContextNote(scope: .chat(id), value: "Manually saved.", source: range.ids[1])
        try await reopened.store.update { live in
            try live.editMemory(.init(live.memorySettings.revision, .save(note)), device: owner)
            try live.editMemory(.init(live.memorySettings.revision, .forget(note.id)), device: owner)
        }
        let forgotten = await reopened.store.snapshot()
        #expect(forgotten.context.forgotten[range.ids[0]] == true && forgotten.context.notes[note.id] == nil)
        #expect(throws: (any Error).self) { try policy.validate(forgotten) }
        #expect(throws: (any Error).self) { try forgotten.reviewInterval(options, device: peer) }
        #expect(forgotten.context.calls.count == prior.context.calls.count)
    }
}
