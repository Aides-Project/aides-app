import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct HandoffInterleavingTests {
    enum Moment: Sendable {
        case queuedQuestion, lateQuestion, progress, queue, withdraw, expired, restricted
    }

    /// Keep the worker's real pre-search snapshot while a paired client
    /// commits an update. This exercises the handoff transaction without
    /// a timing dependency on a background thread or a live provider.
    @Test(arguments: [Moment.queuedQuestion, .lateQuestion, .progress, .queue, .withdraw, .expired, .restricted])
    func deliveryRechecksTheCandidateAndKeepsIndependentMessages(_ moment: Moment) async throws {
        let f = try await AutomationAuthorizationTests.Fixture()
        defer { f.dispose() }
        let service = f.service
        let store = service.store
        let models = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let chat = Chat(title: "Home", role: .task)
        try await store.update { state in
            try state.editAutomation(.object(f.request), device: f.host.id)
            state.app.chats.append(chat)
            state.app.settings.defaultModelID = model.id
            state.revise()
        }
        let message = NewMessage(text: "Pause rule Test", modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: .legacyLookup(model, in: await store.snapshot()))
        let sent = try await service.message(in: chat.id, input: message, deviceID: f.creator.id)
        let task = try #require(sent.tasks.first { $0.chatID == chat.id })
        let route = try #require(ChatModelRoute(model, in: sent))
        let question = "18 加 16 等于多少？"
        let asks = moment == .queuedQuestion || moment == .lateQuestion
        func submit(_ attempt: UUID?) async throws {
            let text = switch moment {
            case .queuedQuestion, .lateQuestion: "插问：" + question
            case .progress, .expired: "进度怎么样？"
            case .queue, .withdraw, .restricted: "不要修改"
            }
            let update = ChatFollowUpRequest(workspaceID: f.workspace, chatID: chat.id, taskID: task.id,
                originMessageID: try #require(task.inputMessageID), attemptID: attempt, requestID: UUID(),
                mode: moment == .queue || moment == .withdraw ? .queue : .steer, text: text, expectedRoute: route, approveCloud: false)
            let ack = try await service.followUp(in: chat.id, input: update, deviceID: f.manager.id)
            let receipt = try #require(ack.chatFollowUps.first)
            #expect(receipt.taskID == task.id && receipt.mode == update.mode)
            if asks { #expect(receipt.status == .received && receipt.answer == nil) }
        }
        if moment == .queuedQuestion { try await submit(nil) }
        let claim = try #require(try await store.claimQueuedReply())
        if moment == .withdraw { try await submit(claim.owner.attemptID) }
        let registry = ComponentRegistry(workspace: service.host.directory)
        let operations = OperationGateway(registry: registry)
        let held = await store.snapshot()
        if moment == .queuedQuestion {
            await #expect(throws: (any Error).self) { try await operations.ruleHandoff(claim: claim, in: held) }
            let update = try #require(held.context.requests[task.id]?.followUps?.first)
            #expect(update.independentQuestion == nil && update.display.text == "插问：" + question)
            #expect(held.handoffs == nil && held.context.calls.isEmpty && held.components.receipts.isEmpty)
            return
        }
        let candidate = try await operations.ruleHandoff(claim: claim, in: held)
        do {
            if moment == .withdraw {
                let queued = try #require(held.chatState(for: f.manager.id).chatFollowUps.first)
                let undo = ChatFollowUpWithdrawal(workspaceID: f.workspace, chatID: chat.id, taskID: task.id,
                    id: queued.id, queuedTaskID: try #require(queued.queuedTaskID))
                _ = try await service.withdrawFollowUp(in: chat.id, input: undo, deviceID: f.manager.id)
            } else {
                try await submit(claim.owner.attemptID)
            }
            if moment == .expired {
                try await store.update { state in
                    state.components.rules[candidate.source.id] = nil
                    state.revise()
                }
            }
            let current = await store.snapshot()
            #expect(throws: (any Error).self) {
                try candidate.validate(claim: claim, in: current, gateway: operations)
            }
        }
        let latest = await store.snapshot()
        if moment != .queue && moment != .withdraw {
            // None of these edits can be silently classified as a separate
            // question or authorize an old transfer with a new revision.
            let edit = try #require(latest.context.requests[task.id]?.followUps?.first)
            #expect(edit.display.mode == .steer && edit.independentQuestion == nil && edit.sideDispatchID == nil)
            #expect(edit.display.answer == nil && latest.context.calls.isEmpty)
            var refreshed = candidate
            refreshed.searchRevision = latest.app.revision
            let attempt = refreshed
            await #expect(throws: (any Error).self) {
                try await operations.deliverHandoff(attempt, claim: claim, store: store)
            }
            let stopped = await store.snapshot()
            #expect(stopped.handoffs == nil && stopped.runs.count == 1 && stopped.components.receipts.isEmpty)
            return
        }
        let current = try await operations.ruleHandoff(claim: claim, in: latest)
        _ = try await operations.deliverHandoff(current, claim: claim, store: store)
        let done = await store.snapshot()
        let receipt = try #require(done.chatState(for: f.manager.id).chatFollowUps.first)
        #expect(done.context.calls.isEmpty)
        let record = try #require(done.handoffs?.records.values.first)
        #expect(done.handoffs?.records.count == 1 && record.status == .delivered)
        #expect(record.proposal.source == candidate.source && record.proposal.action == .pauseRule)
        #expect(done.app.chats.first { $0.id == record.targetChatID }?.messages.count == 1)
        #expect(done.runs.filter { $0.handoffID == record.id }.count == 1)
        let replay = try await operations.deliverHandoff(record.proposal, claim: claim, store: store)
        #expect(replay == record.id && done.components.rules == held.components.rules)
        if moment == .queue {
            #expect(receipt.status == .queued && receipt.queuedTaskID != nil)
            #expect(try await store.claimQueuedReply()?.run.id == receipt.queuedTaskID)
        } else {
            if moment == .withdraw { #expect(receipt.status == .withdrawn) }
            let target = try #require(try await store.claimQueuedReply())
            #expect(target.run.id == record.targetTaskID)
            let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                       localModels: models.library, client: .init())
            let result = try await AreaHandoffExecution.run(target, gateway: gateway, registry: registry)
            #expect(result == .waiting)
            let pending = await store.snapshot()
            #expect(pending.agentReceipts(target.run.id).count == 1 && pending.components.rules == held.components.rules)
        }
    }
}
