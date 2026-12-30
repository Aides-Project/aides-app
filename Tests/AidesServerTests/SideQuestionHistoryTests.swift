import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct SideQuestionHistoryTests {
    @Test func receiptsAreRecheckedAtDispatchAndStayOutOfDiscovery() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let original = "Write a one-sentence invitation."
        let side = "Side question: What is the name of the small bird?"
        let sideAnswer = "Wren ZT82."
        let main = "Come see us tomorrow."
        let request = NewMessage(text: original, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: request, deviceID: f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let receipt = try await f.sendFollowUp(to: parent, mode: .steer, side, by: f.peer)
        let next = try await f.sendFollowUp(to: parent, mode: .queue, "Repeat the side answer.", by: f.owner)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                #expect(request.context.currentMessage.sourceMessageID == parent.origin)
                #expect(request.context.userUpdates == [side])
                return ModelOutput(text: sideAnswer + " " + main, inputTokens: 20, outputTokens: 8)
            })
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        let registry = ComponentRegistry(workspace: service.host.directory)
        let outcome = await AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
                                         registry: registry, useLoop: true).run()
        try #require(outcome == .completed)
        let claim = try #require(try await store.claimQueuedReply())
        try #require(claim.run.id == next.queuedTaskID)
        let state = await store.snapshot()
        let id = parent.run.id
        let item = try #require(state.context.requests[id]?.followUps?.first)
        let call = try #require(state.context.requests[id]?.steeredReplyID)
        #expect(!item.legacyDelivery && item.display.answer == nil)
        #expect(item.steeringText == side && item.display.status == .applied)
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: model,
                                            registry: registry, base: base)
        let plan = try session.plan(.reply, model: model)
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        try policy.validate(state, verifyFiles: false)
        let pair = plan.input.history
        try #require(pair.count == 2)
        #expect(pair[0].role == .user && pair[0].sourceMessageID == parent.origin && pair[0].text.contains(side))
        #expect(pair[1].role == .assistant && pair[1].sourceMessageID == id && pair[1].text.contains(sideAnswer))
        #expect(pair.allSatisfy { $0.localOnly == true })
        #expect(!pair[0].text.contains(sideAnswer) && !pair[1].text.contains(side))
        #expect(session.history.planningTurns.isEmpty && session.history.search("ZT82").isEmpty)
        #expect(!session.history.recent.contains { $0.text.contains(sideAnswer) })
        #expect(!MemoryWorkspaceAdapter.canReference(id, in: state))
        #expect(state.context.summaries[id] == nil)
        let chat = try #require(state.app.chats.first { $0.id == f.chat.id })
        let index = try #require(chat.messages.firstIndex { $0.id == claim.origin })
        #expect(ChatHistory(state, chat: chat, before: index, work: claim.run, local: false).recent.isEmpty)

        func reject(_ change: (inout ServerState) -> Void) throws {
            var changed = state
            change(&changed)
            let rebuilt = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: changed)
            #expect(rebuilt.history.isEmpty)
            #expect(throws: (any Error).self) { try policy.validate(changed, verifyFiles: false) }
        }
        try reject { $0.context.requests[id]?.followUps?[0].display.answer = "Substituted." }
        try reject { $0.context.requests[id]?.followUps?[0].sideReplyDigest = "stale" }
        try reject { $0.context.requests[id]?.followUps?[0].sideDispatchID = UUID() }
        try reject { $0.context.requests[id]?.followUps?[0].independentQuestion = false }
        var privateAnswer = item
        privateAnswer.display.answer = "sk-" + String(repeating: "Q", count: 36)
        try reject { $0.context.requests[id]?.followUps?[0] = privateAnswer }
        try reject { $0.context.calls[call]?.receivedAt = nil }
        try reject { $0.context.requests[id]?.needsNewApproval = true }
        try reject { $0.contextVisibility = [parent.origin: 0] }
        try reject { $0.context.forgotten[receipt.id] = true }
        try reject { $0.app.devices.removeAll { $0.id == f.peer } }
    }
}
