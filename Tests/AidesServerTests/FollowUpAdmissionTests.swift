import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

private extension ContinuityConversation {
    func addition(_ target: ClaimedReply, _ mode: ChatFollowUpMode, _ text: String,
                  request: UUID = UUID(), stale: Bool = false) async throws -> ChatFollowUpRequest {
        let state = await service.store.snapshot()
        return ChatFollowUpRequest(workspaceID: target.owner.workspaceID, chatID: target.chatID, taskID: target.run.id,
            originMessageID: target.origin, attemptID: stale ? UUID() : target.owner.attemptID,
            requestID: request, mode: mode, text: text, expectedRoute: try #require(ChatModelRoute(fixture.model, in: state.app)),
            approveCloud: false)
    }

    func submit(_ input: ChatFollowUpRequest, peer: Bool = false) async throws -> AppState {
        try await service.followUp(in: input.chatID, input: input, deviceID: peer ? fixture.peer : fixture.owner)
    }
}

struct FollowUpAdmissionTests {
    @Test(arguments: ["Tell me the code.", "Just the name from your previous answer."])
    func wordsNeitherExpandNorReplaceTheApprovedSources(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("The first code was green.", answer: "Noted.")
        try await chat.reply("Now make the code blue.", answer: "Done.")
        let active = try await chat.submit(text, peer: true)
        let before = await f.service.store.snapshot()
        let original = try #require(before.context.requests[active.run.id])
        let frozen = try TaskBasis.fingerprint(original.basis)
        let choices = try TaskBasis.fingerprint(original.selection)
        let updates = ["The scope is our final exchange.", "只看我的消息。", "Also read the earlier records."]
        for update in updates {
            let addition = try await chat.addition(active, .steer, update)
            _ = try await chat.submit(addition, peer: true)
        }
        let after = await f.service.store.snapshot()
        let pin = try #require(after.context.requests[active.run.id])
        #expect(pin.steering.entries.map(\.text) == updates)
        #expect(try TaskBasis.fingerprint(pin.basis) == frozen)
        #expect(try TaskBasis.fingerprint(pin.selection) == choices)
        #expect(after.runs.count == before.runs.count && after.context.calls.count == before.context.calls.count)
        let separate = try await chat.addition(active, .queue, "Write a fresh greeting.")
        _ = try await chat.submit(separate, peer: true)
        let queued = await f.service.store.snapshot()
        #expect(queued.context.requests[active.run.id]?.steering == pin.steering)
        let child = try #require(queued.context.requests.values.first(where: { $0.queuedAfter == active.run.id }))
        #expect(child.steering.entries.isEmpty && child.taskID != active.run.id)
    }

    @Test(arguments: ["steer", "queue", "changed", "deleted", "ended"])
    func homeCitationBindsOnlyTheReviewedRunningTurn(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let active = try await chat.submit("Prepare a draft.", peer: true)
        var ask = HomeAgentAction(workspaceID: active.owner.workspaceID, action: .ask)
        ask.question = "Which tasks are running?"
        ask.language = "en"
        ask.conversationID = UUID()
        let ordinary = try await f.service.homeAction(ask, device: f.owner)
        #expect(ordinary.continuations == nil)
        #expect(ordinary.conversations.first?.turns.last?.tasks == nil)
        // Running tasks are not a new scope query. A retained citation must
        // still bind the exact visible task, viewer and live attempt.
        ask.question = "Archived running task"
        ask.conversationID = UUID()
        let snapshot = try await f.service.fixtureHomeHistory(ask, device: f.owner, tasks: [active.run.id])
        let home = try #require(snapshot.continuations?.first)
        let turn = try #require(snapshot.conversations.first { $0.id == home.conversationID }?.turns.last)
        #expect(home.conversationID == ask.conversationID && turn.tasks == [home.task])
        #expect(home.task.taskID == active.run.id && home.attemptID == active.owner.attemptID)
        #expect(home.viewer == f.owner && home.origin == f.peer)
        #expect(try await f.service.homeSnapshot(f.peer).continuations == nil)
        var open = HomeAgentAction(workspaceID: active.owner.workspaceID, action: .openTask)
        open.conversationID = home.conversationID
        open.task = home.task
        _ = try await f.service.homeAction(open, device: f.owner)
        let unchanged = await f.service.store.snapshot()
        #expect(unchanged.runs.count == 1 && unchanged.chatState(for: f.owner).chatFollowUps.isEmpty)
        let mode: ChatFollowUpMode = change == "queue" ? .queue : .steer
        var request = try await chat.addition(active, mode, "Only use the outline.")
        request.homeTask = home
        let wire = try JSONEncoder().encode(request)
        let payload = String(decoding: wire, as: UTF8.self)
        #expect(!payload.contains("Which tasks are running?") && !payload.contains(turn.question))
        let ready = try JSONDecoder().decode(ChatFollowUpRequest.self, from: wire)
        await #expect(throws: (any Error).self) { try await chat.submit(ready, peer: true) }
        if change == "deleted" {
            var remove = HomeAgentAction(workspaceID: active.owner.workspaceID, action: .delete)
            remove.conversationID = home.conversationID
            _ = try await f.service.homeAction(remove, device: f.owner)
        } else if change == "changed" {
            let replacement = try await chat.addition(active, .steer, "Use sections A and B.")
            _ = try await chat.submit(replacement, peer: true)
        } else if change == "ended" {
            _ = try await f.service.cancelTask(active.run.id, deviceID: f.peer)
        } else {
            let received = try await chat.submit(ready)
            let again = try await chat.submit(ready)
            #expect(received.revision == again.revision && again.chatFollowUps.count == 1)
            let receipt = try #require(again.chatFollowUps.first)
            #expect(receipt.taskID == active.run.id && receipt.mode == mode && receipt.text == ready.text)
            #expect(receipt.status == (mode == .queue ? .queued : .received))
            #expect(again.tasks.count == (mode == .queue ? 2 : 1))
            return
        }
        let before = await f.service.store.snapshot()
        await #expect(throws: (any Error).self) { try await chat.submit(ready) }
        let after = await f.service.store.snapshot()
        #expect(after.app.revision == before.app.revision && after.runs.count == before.runs.count)
        #expect(after.chatState(for: f.owner).chatFollowUps == before.chatState(for: f.owner).chatFollowUps)
    }

    @Test func simultaneousDeliveryPreservesOneReceiptPerSenderAndAttempt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Draft the comparison.")
        let initial = await f.service.store.snapshot()
        let request = try await chat.addition(parent, .steer, "Limit it to three items.")
        async let first = chat.submit(request)
        async let retry = chat.submit(request)
        async let peer = chat.submit(request, peer: true)
        let (a, b, _) = try await (first, retry, peer)
        #expect(!a.chatFollowUps.isEmpty && !b.chatFollowUps.isEmpty)
        let live = await f.service.store.snapshot()
        let view = live.chatState(for: f.owner)
        #expect(view.supportsChatFollowUps && !live.chatState.supportsChatFollowUps)
        #expect(live.chatState.chatFollowUps.isEmpty)
        #expect(view.revision == initial.app.revision + 2)
        #expect(view.chatFollowUps.map(\.sequence) == [1, 2])
        #expect(Set(view.chatFollowUps.map(\.id)).count == 2)
        #expect(view.chatFollowUps.allSatisfy { $0.status == .received && $0.taskID == parent.run.id &&
            $0.attemptID == request.attemptID && $0.progress?.taskID == parent.run.id && $0.answer == nil })
        #expect(live.runs.count == 1 && live.runs[0].status == .running)
        #expect(view.chats.first?.messages.count == 1)
        let changed = try await chat.addition(parent, .queue, "Replace it.", request: request.requestID)
        let stale = try await chat.addition(parent, .steer, "Old target.", stale: true)
        await #expect(throws: (any Error).self) { try await chat.submit(changed) }
        await #expect(throws: (any Error).self) { try await chat.submit(stale) }
        await #expect(throws: (any Error).self) {
            try await f.service.followUp(in: UUID(), input: request, deviceID: f.owner)
        }
        await #expect(throws: (any Error).self) {
            try await f.service.followUp(in: f.chat.id, input: request, deviceID: UUID())
        }
        let ordinary = NewMessage(text: request.text, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, requestID: request.requestID)
        await #expect(throws: (any Error).self) {
            try await f.service.message(in: f.chat.id, input: ordinary, deviceID: f.owner)
        }
        _ = try await f.service.cancelTask(parent.run.id, deviceID: f.owner)
        let duplicate = try await chat.submit(request)
        #expect(duplicate.chatFollowUps.count == 2 && duplicate.chatFollowUps.allSatisfy { $0.status == .unapplied })
        let late = try await chat.addition(parent, .queue, "Late message.")
        await #expect(throws: (any Error).self) { try await chat.submit(late) }
        #expect(await f.service.store.snapshot().runs.count == 1)
    }

    @Test func queueSeesCompletedPredecessorOnlyWhenItsTurnStarts() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Choose a title.")
        let first = try await chat.addition(parent, .queue, "Use that title in a caption.")
        let second = try await chat.addition(parent, .queue, "Then write a sketch. FUTURE77.")
        let accepted = try await chat.submit(first, peer: true)
        let again = try await chat.submit(first, peer: true)
        #expect(again.revision == accepted.revision)
        let both = try await chat.submit(second)
        #expect(both.chatFollowUps.map(\.status) == [.queued, .queued])
        let initial = try await chat.plan(parent)
        #expect(initial.input.history.isEmpty)
        #expect(initial.input.currentMessage.text == "Choose a title.")
        try await chat.complete(parent, initial, answer: "Amber Night AR53")
        let claim = try #require(try await f.service.store.claimQueuedReply())
        #expect(claim.run.id == both.chatFollowUps.first?.queuedTaskID)
        let pin = try #require(await f.service.store.snapshot().context.requests[claim.run.id])
        #expect(pin.deviceID == f.peer && pin.queuedAfter == parent.run.id)
        #expect((pin.queueHistoryRevision ?? 0) > pin.cutoff)
        let next = try await chat.plan(claim)
        #expect(next.input.history.contains { $0.role == .assistant && $0.text.contains("AR53") })
        #expect(!next.input.history.contains { $0.text.contains("FUTURE77") })
        let withdrawal = ChatFollowUpWithdrawal(workspaceID: first.workspaceID, chatID: first.chatID,
            taskID: first.taskID, id: claim.origin, queuedTaskID: claim.run.id)
        await #expect(throws: (any Error).self) {
            try await f.service.withdrawFollowUp(in: f.chat.id, input: withdrawal, deviceID: f.peer)
        }
        try await chat.complete(claim, next, answer: "Caption MM61")
        let last = try #require(try await f.service.store.claimQueuedReply())
        #expect(last.run.id == both.chatFollowUps.last?.queuedTaskID)
        let final = try await chat.plan(last)
        #expect(final.input.history.contains { $0.role == .assistant && $0.text.contains("MM61") })
        #expect(await f.service.store.snapshot().chatState(for: f.owner).chatFollowUps.map(\.status) == [.started, .started])
    }

    @Test func lostWorkerClaimAndConcurrentResumesDoNotStartASecondAttempt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let head = try await chat.submit("Suggest one afternoon activity.")
        let queued = try await chat.addition(head, .queue, "Which activity did you choose?")
        let accepted = try await chat.submit(queued, peer: true)
        let task = try #require(accepted.chatFollowUps.first?.queuedTaskID)
        try await chat.complete(head, try await chat.plan(head), answer: "Hiking.")

        // Simulate losing the return from the worker's durable claim. No
        // model or operation has been dispatched for this attempt.
        let store = f.service.store
        let lost = try #require(try await store.claimQueuedReply())
        #expect(lost.run.id == task)
        #expect(try await store.claimQueuedReply() == nil)
        let reopened = try await AidesService(host: f.service.host)
        let replay = try await reopened.followUp(in: queued.chatID, input: queued, deviceID: f.peer)
        #expect(replay.chatFollowUps.compactMap(\.queuedTaskID) == [task])
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let progress = try await reopened.taskProgress(task, after: 0, deviceID: f.peer)
        let sequence = try #require(progress.summary?.sequence)
        @Sendable func resume(_ device: UUID) async -> Bool {
            (try? await reopened.resumeTask(task, after: sequence, deviceID: device)) != nil
        }
        async let a = resume(f.owner)
        async let b = resume(f.peer)
        let resumed = await [a, b]
        #expect(resumed.filter { $0 }.count == 1)
        let current = try #require(try await reopened.store.claimQueuedReply())
        #expect(current.run.id == task && current.origin == lost.origin)
        #expect(current.owner.attemptID != lost.owner.attemptID)
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let state = await reopened.store.snapshot()
        try current.validate(in: state, model: f.model)
        #expect(throws: ObsoleteAttempt.self) { try lost.validate(in: state, model: f.model) }
        #expect(state.runs.filter { $0.id == task }.count == 1)
        #expect(!state.context.calls.values.contains { $0.taskID == task })
    }

    @Test func interruptedHeadBlocksQueueUntilCancelledAndWithdrawalSurvivesRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Work in stages.")
        let first = try await chat.addition(parent, .queue, "Withdraw this.")
        let next = try await chat.addition(parent, .queue, "Keep this.")
        let accepted = try await chat.submit(first)
        let item = try #require(accepted.chatFollowUps.first)
        let remove = ChatFollowUpWithdrawal(workspaceID: first.workspaceID, chatID: first.chatID, taskID: first.taskID,
            id: item.id, queuedTaskID: try #require(item.queuedTaskID))
        let other = try await chat.submit(next, peer: true)
        let removed = try await f.service.withdrawFollowUp(in: first.chatID, input: remove, deviceID: f.owner)
        #expect(removed.chatFollowUps.map(\.status) == [.withdrawn, .queued])
        let reopened = try await AidesService(host: f.service.host)
        let after = await reopened.store.snapshot()
        #expect(after.runs.first?.status == .waiting)
        #expect(try await reopened.store.claimQueuedReply() == nil)
        let retried = try await reopened.followUp(in: next.chatID, input: next, deviceID: f.peer)
        #expect(retried.chatFollowUps == removed.chatFollowUps)
        let duplicate = try await reopened.withdrawFollowUp(in: first.chatID, input: remove, deviceID: f.owner)
        #expect(duplicate.revision == retried.revision)
        _ = try await reopened.cancelTask(parent.run.id, deviceID: f.owner)
        let claim = try #require(try await reopened.store.claimQueuedReply())
        #expect(claim.run.id == other.chatFollowUps.last?.queuedTaskID)
        #expect(claim.run.inputMessageID != item.id)
    }

    @Test func earlySubmissionAndLaterAttemptUseDifferentTargets() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let message = NewMessage(text: "Use the first draft.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil)
        let before = try await f.service.message(in: f.chat.id, input: message, deviceID: f.owner)
        let queued = try #require(before.tasks.first)
        let state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let origin = try #require(queued.inputMessageID)
        let route = try #require(ChatModelRoute(f.model, in: before))
        @Sendable func early() -> ChatFollowUpRequest {
            .init(workspaceID: workspace, chatID: f.chat.id, taskID: queued.id, originMessageID: origin,
                attemptID: nil, requestID: UUID(), mode: .steer, text: "Keep the first paragraph.",
                expectedRoute: route, approveCloud: false)
        }
        let chat = ContinuityConversation(fixture: f)
        let first = early()
        let receipt = try await chat.submit(first, peer: true)
        #expect(receipt.chatFollowUps.first?.progress?.phase == .queued)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        await #expect(throws: (any Error).self) { try await chat.submit(early()) }
        let duplicate = try await chat.submit(first, peer: true)
        #expect(duplicate.chatFollowUps == receipt.chatFollowUps)
        let stale = try await chat.addition(claim, .queue, "Another item.")
        try await f.service.store.update { try $0.stopReply(claim, status: .waiting, reason: "interrupted") }
        let resumed = try await f.service.resumeTask(queued.id, deviceID: f.owner)
        let pending = try #require(resumed.tasks.first?.followUpAttemptID)
        #expect(pending != claim.owner.attemptID)
        await #expect(throws: (any Error).self) { try await chat.submit(stale) }
        let beforeLaunch = ChatFollowUpRequest(workspaceID: workspace, chatID: f.chat.id,
            taskID: queued.id, originMessageID: origin, attemptID: pending, requestID: UUID(),
            mode: .steer, text: "Use read-only mode.", expectedRoute: route, approveCloud: false)
        let updated = try await chat.submit(beforeLaunch)
        #expect(updated.chatFollowUps.last?.progress?.phase == .resumed)
        #expect(updated.chatFollowUps.last?.attemptID == pending)
        let next = try #require(try await f.service.store.claimQueuedReply())
        #expect(next.run.id == claim.run.id && next.owner.attemptID == pending)
        await #expect(throws: (any Error).self) { try await chat.submit(stale) }
        let current = try await chat.addition(next, .queue, "Another item.")
        let result = try await chat.submit(current)
        #expect(result.chatFollowUps.map(\.attemptID) == [nil, pending, next.owner.attemptID])
        #expect(result.chatFollowUps.map(\.sequence) == [1, 2, 3])
        let reloaded = try await AidesService(host: f.service.host)
        #expect(await reloaded.store.snapshot().chatState(for: f.owner).chatFollowUps == result.chatFollowUps)
    }

    @Test func revokedQueueAuthorCannotResumeOrMoveTheirMessage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Write a comment.")
        let request = try await chat.addition(parent, .queue, "Write the caption.")
        _ = try await chat.submit(request, peer: true)
        var moved = await f.service.store.snapshot()
        let child = try #require(moved.runs.last)
        moved.context.requests[child.id]?.queuedAfter = UUID()
        #expect(throws: StorageError.self) { try moved.validateRuns() }
        let revoked = try await f.service.revoke(f.peer, deviceID: f.owner)
        #expect(revoked.chatFollowUps.first?.status == .withdrawn)
        #expect(revoked.tasks.first?.status == .running)
        await #expect(throws: (any Error).self) { try await chat.submit(request, peer: true) }
        _ = try await f.service.cancelTask(parent.run.id, deviceID: f.owner)
        #expect(try await f.service.store.claimQueuedReply() == nil)
        let reopened = try await AidesService(host: f.service.host)
        #expect(try await reopened.store.claimQueuedReply() == nil)
    }

    @Test func unpairingAnEarlierAuthorDoesNotEraseTheOwnersSavedConversation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Choose a title for my story.")
        let steer = try await chat.addition(parent, .steer, "Keep it short.")
        let queue = try await chat.addition(parent, .queue, "Use that title in a caption.")
        _ = try await chat.submit(steer, peer: true)
        _ = try await chat.submit(queue)
        let gateway = ModelGateway(host: f.service.host, store: f.service.store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: ModelClient())
        let status = await AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: chat.registry, useLoop: true).run()
        try #require(status == .completed)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let active = await f.service.store.snapshot()
        let trace = try #require(active.context.traces[parent.run.id])
        #expect(trace.restricted)
        #expect(active.chatState(for: f.owner).chatFollowUps.map(\.status) == [.applied, .started])
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.contains { $0.sourceMessageID == parent.run.id && $0.role == .assistant })
        #expect(plan.input.history.contains { $0.sourceMessageID == parent.origin && $0.role == .user &&
            $0.text.contains(steer.text) && $0.localOnly == nil })
        _ = try await f.service.revoke(f.peer, deviceID: f.owner)
        let after = try await chat.plan(claim)
        #expect(after.input.history.map(\.text) == plan.input.history.map(\.text))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        let revoked = await f.service.store.snapshot()
        try policy.validate(revoked, verifyFiles: false)
        let owner = try revoked.currentChatDocument(chatID: f.chat.id, device: f.owner)
        #expect(owner.entries.contains { $0.text == steer.text })
        #expect(throws: (any Error).self) {
            try revoked.currentChatDocument(chatID: f.chat.id, device: f.peer)
        }
    }

    @Test(arguments: [4096, 8192])
    func manualLocalSuccessorRecoversAppliedCorrectionsAfterRestart(window: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let peer = f.peer
        try await store.update { state in
            state.app.models[0].contextLength = window
            state.revise()
        }
        let model = try #require(await store.snapshot().app.models.first)
        let chat = ContinuityConversation(fixture: f)
        let original = "Write four lines using room number DF72."
        let parent = try await chat.submit(original)
        let first = try await chat.addition(parent, .steer, "Correction, change it to AB49.")
        let final = try await chat.addition(parent, .steer, "Keep the rhythm. Use RV35 instead.")
        _ = try await chat.submit(first, peer: true)
        _ = try await chat.submit(final)
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let runtime = AgentRuntime(parent, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: chat.registry, useLoop: true)
        try #require(await runtime.run() == .completed)
        let live = try await AidesService(host: service.host)
        let question = "What room number did I personally choose last?"
        let request = NewMessage(text: question, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil)
        _ = try await live.message(in: f.chat.id, input: request, deviceID: peer)
        let claim = try #require(try await live.store.claimQueuedReply())
        let state = await live.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        #expect(pin.queuedAfter == nil)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: model,
                                            registry: chat.registry, base: base)
        let plan = try session.plan(.reply, model: model)
        let history = plan.input.history
        #expect(history.map(\.sourceMessageID) == [parent.origin, parent.run.id])
        let entry = try #require(history.first)
        #expect(entry.role == .user && entry.localOnly == nil)
        let a = try #require(entry.text.range(of: original))
        let b = try #require(entry.text.range(of: first.text))
        let c = try #require(entry.text.range(of: final.text))
        #expect(a.upperBound < b.lowerBound && b.upperBound < c.lowerBound)
        #expect(history.last?.role == .assistant && plan.input.currentMessage.text == question)
        #expect(session.history.planningTurns.map { $0.map(\.text) } == [history.map(\.text)])
        #expect(session.history.search("RV35").isEmpty) // Included in recent history.
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: chat.registry)
        try policy.validate(state, verifyFiles: false)
        var missingReceipt = state
        missingReceipt.context.requests[parent.run.id]?.steeredReplyID = nil
        try policy.validate(missingReceipt, verifyFiles: false)
        var withdrawn = state
        let slot = try #require(withdrawn.app.chats.firstIndex { $0.id == f.chat.id })
        withdrawn.app.chats[slot].messages.removeAll { $0.id == parent.origin || $0.id == parent.run.id }
        #expect(throws: (any Error).self) { try policy.validate(withdrawn, verifyFiles: false) }
    }

    @Test func unstartedHeadIsWithdrawableEvenWhenAnotherChatHasTheWorker() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Write a draft.")
        let other = Chat(title: "Other", role: .task, projectID: f.project.id, areaID: f.project.areaID)
        try await f.service.store.update { state in
            state.app.chats.append(other)
            state.revise()
        }
        let otherText = NewMessage(text: "Other task.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil)
        _ = try await f.service.message(in: other.id, input: otherText, deviceID: f.peer)
        let queued = try await chat.addition(parent, .queue, "Next document.")
        let receipt = try #require(try await chat.submit(queued).chatFollowUps.first)
        _ = try await f.service.cancelTask(parent.run.id, deviceID: f.owner)
        let busy = try #require(try await f.service.store.claimQueuedReply())
        try #require(busy.chatID == other.id)
        let id = try #require(receipt.queuedTaskID)
        let premature = ChatFollowUpRequest(workspaceID: queued.workspaceID, chatID: f.chat.id, taskID: id,
            originMessageID: receipt.id, attemptID: nil, requestID: UUID(), mode: .steer, text: "Add a statement.",
            expectedRoute: queued.expectedRoute, approveCloud: false)
        await #expect(throws: (any Error).self) { try await chat.submit(premature) }
        let withdrawal = ChatFollowUpWithdrawal(workspaceID: queued.workspaceID, chatID: f.chat.id,
            taskID: parent.run.id, id: receipt.id, queuedTaskID: id)
        let after = try await f.service.withdrawFollowUp(in: f.chat.id, input: withdrawal, deviceID: f.owner)
        #expect(after.chatFollowUps.first?.status == .withdrawn)
        #expect(after.tasks.first(where: { $0.id == busy.run.id })?.status == .running)
    }

    @Test func cancelledPredecessorDoesNotBecomeAnOlderAnswer() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let older = try await chat.reply("Suggest a design.", answer: "Olive BL83.")
        let parent = try await chat.submit("Find a different design.")
        _ = try await chat.submit(chat.addition(parent, .queue, "Continue."))
        _ = try await f.service.cancelTask(parent.run.id, deviceID: f.owner)
        let queue = try #require(try await f.service.store.claimQueuedReply())
        let plan = try await chat.plan(queue)
        #expect(plan.input.history.map(\.sourceMessageID) == [older.claim.origin, older.claim.run.id])
        #expect(plan.input.history.last?.text == "Olive BL83.")
    }
}
