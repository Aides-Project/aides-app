import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct SideQuestionHistoryTests {
    @Test(arguments: [false, true])
    func receiptsAreRecheckedAtDispatchAndStayOutOfDiscovery(_ reopen: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let original = "Write a one-sentence invitation."
        let side = "Side question: What is the name of the small bird?"
        let sideAnswer = "Wren ZT82."
        let response = sideAnswer + " Come see us tomorrow."
        let queued = "Repeat the side answer."
        let request = NewMessage(text: original, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let receipt = try await f.sendFollowUp(to: parent, mode: .steer, side, by: f.peer)
        let next = try await f.sendFollowUp(to: parent, mode: .queue, queued, by: f.owner)

        // An expired approval stops an active predecessor. It cannot finish
        // with a new-approval flag or release the queue while still waiting.
        var waiting = await store.snapshot()
        try waiting.stopReply(parent, status: .waiting, reason: "Approval expired", needsApproval: true)
        #expect(waiting.context.requests[parent.run.id]?.needsNewApproval == true)
        #expect(waiting.claimableReply == nil)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                #expect(request.context.currentMessage.sourceMessageID == parent.origin)
                #expect(request.context.userUpdates == [side])
                return ModelOutput(text: response, inputTokens: 20, outputTokens: 8)
            })
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        let registry = ComponentRegistry(workspace: service.host.directory)
        let outcome = await AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
                                         registry: registry, useLoop: true).run()
        try #require(outcome == .completed)
        let live = reopen ? try await AidesService(host: service.host) : service
        if reopen { _ = try await ReviewTestLibrary(root: f.root, store: live.store) }
        let claim = try #require(try await live.store.claimQueuedReply())
        try #require(claim.run.id == next.queuedTaskID && claim.origin == next.id)
        let state = await live.store.snapshot()
        let id = parent.run.id
        let prior = try #require(state.context.requests[id])
        let item = try #require(prior.followUps?.first)
        let call = try #require(prior.steeredReplyID)
        let calls = state.context.calls.filter { $0.value.taskID == id && $0.value.purpose == .reply }
        #expect(calls.count == 1 && calls[call]?.receivedAt != nil)
        #expect(prior.steering.entries.map(\.id) == [receipt.id])
        #expect(prior.followUps?.last?.display.status == .started)
        #expect(!item.legacyDelivery && item.display.answer == nil)
        #expect(item.steeringText == side && item.display.status == .applied)
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.queuedAfter == id && pin.steering.entries.isEmpty)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: model,
                                            registry: registry, base: base)
        let plan = try session.plan(.reply, model: model)
        #expect(plan.input.currentMessage.text == queued && plan.input.userUpdates.isEmpty)
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        try policy.validate(state, verifyFiles: false)
        let pair = plan.input.history
        try #require(pair.count == 2)
        let amended = try ModelContext.priorUserText(original, updates: [side])
        #expect(pair[0].role == .user && pair[0].sourceMessageID == parent.origin && pair[0].text == amended)
        #expect(pair[1].role == .assistant && pair[1].sourceMessageID == id && pair[1].text == response)
        #expect(pair.allSatisfy { $0.localOnly == true })
        #expect(!pair[0].text.contains(sideAnswer) && !pair[1].text.contains(side))
        #expect(session.history.planningTurns.isEmpty && session.history.search("ZT82").isEmpty)
        // Only the single delivered main reply exists in the raw chat. The
        // full amendment belongs to the verified local reply context alone.
        #expect(session.history.recent.map(\.id) == [parent.origin, id])
        #expect(session.history.recent.map(\.text) == [original, response])
        #expect(session.history.planningRevision(id) == nil)
        #expect(!MemoryWorkspaceAdapter.canReference(id, in: state))
        #expect(state.context.summaries[id] == nil)
        let chat = try #require(state.app.chats.first { $0.id == f.chat.id })
        let index = try #require(chat.messages.firstIndex { $0.id == claim.origin })
        #expect(ChatHistory(state, chat: chat, before: index, work: claim.run, local: false).recent.isEmpty)

        func reject(_ reason: String, _ change: (inout ServerState) -> Void) throws {
            var changed = state
            change(&changed)
            let rebuilt = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: changed)
            #expect(rebuilt.history.isEmpty, "\(reason)")
            #expect(throws: (any Error).self, "\(reason)") { try policy.validate(changed, verifyFiles: false) }
        }
        try reject("substituted answer") { $0.context.requests[id]?.followUps?[0].display.answer = "Substituted." }
        try reject("side digest") { $0.context.requests[id]?.followUps?[0].sideReplyDigest = "stale" }
        try reject("side dispatch") { $0.context.requests[id]?.followUps?[0].sideDispatchID = UUID() }
        try reject("legacy flag") { $0.context.requests[id]?.followUps?[0].independentQuestion = false }
        var split = item
        split.independentQuestion = true
        split.display.answer = sideAnswer
        split.sideReplyID = call
        split.sideDispatchID = call
        try reject("old split reusing the main receipt") { $0.context.requests[id]?.followUps?[0] = split }
        var privateAnswer = item
        privateAnswer.display.answer = "sk-" + String(repeating: "Q", count: 36)
        try reject("private answer") { $0.context.requests[id]?.followUps?[0] = privateAnswer }
        try reject("missing main receipt") { $0.context.calls[call]?.receivedAt = nil }
        try reject("original excluded") { $0.contextVisibility = [parent.origin: 0] }
        try reject("amendment forgotten") { $0.context.forgotten[receipt.id] = true }
        try reject("submitting peer revoked") { $0.app.devices.removeAll { $0.id == f.peer } }

        var stopped = state
        try stopped.stopReply(claim, status: .waiting, reason: "Approval expired", needsApproval: true)
        #expect(stopped.context.requests[claim.run.id]?.needsNewApproval == true)
        #expect(throws: (any Error).self) { try policy.validate(stopped, verifyFiles: false) }
    }
}
