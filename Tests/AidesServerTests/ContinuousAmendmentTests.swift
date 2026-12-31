import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Exercise the actual follow-up admission, paired projection and durable
/// review fence. Only fabricated messages and model/operation receipts enter.
struct ContinuousAmendmentTests {
    @Test func manyCorrectionsAndLargeIndependentQueueSurviveRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let conversation = ContinuityConversation(fixture: f)
        let parent = try await conversation.submit("Prepare the short note.", peer: true)
        let service = f.service
        let queued = (1...3).map { "Later \($0) " + String(repeating: "林", count: 3800) }
        // This already exceeds the old combined byte ceiling, but no queue
        // message is part of the active request's input.
        for text in queued { try await f.sendFollowUp(to: parent, mode: .queue, text) }
        let updates = (1...26).map { "Use number \($0)." }
        for (n, update) in updates.enumerated() {
            let ack = try await f.sendFollowUp(to: parent, mode: .steer, update, by: n.isMultiple(of: 2) ? f.peer : f.owner)
            #expect(ack.sequence == queued.count + n + 1)
        }
        await #expect(throws: (any Error).self) {
            try await f.sendFollowUp(to: parent, mode: .steer, String(repeating: "a", count: 4001))
        }
        let current = await service.store.snapshot()
        let pin = try #require(current.context.requests[parent.run.id])
        let plan = try await conversation.plan(parent).incorporating(pin.steering, model: f.model)
        #expect(plan.input.userUpdates == updates)
        let text = try plan.input.reviewableText()
        #expect(!queued.contains { text.contains(String($0.prefix(9))) })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let result = await AgentRuntime(parent, gateway: gateway, notifications: service.jobs.notifications,
                                        registry: conversation.registry, useLoop: true).run()
        try #require(result == .completed)
        let restored = try await AidesService(host: service.host)
        let snapshot = await restored.store.snapshot()
        let receipts = snapshot.chatState(for: f.peer).chatFollowUps
        #expect(receipts == snapshot.chatState(for: f.owner).chatFollowUps)
        #expect(receipts.filter { $0.status == .applied }.map(\.text) == updates)
        #expect(receipts.filter { $0.status == .queued }.map(\.text) == queued)
        #expect(snapshot.context.requests[parent.run.id]?.steering == pin.steering)
        #expect(snapshot.runs.count == 1 + queued.count)
        let next = try #require(try await restored.store.claimQueuedReply())
        #expect(next.run.id == receipts.first?.queuedTaskID)
    }

    enum Review: CaseIterable, Sendable { case ordinary, oneShotTeam, continuingTeam }

    @Test(arguments: Review.allCases)
    func aReviewedAmendmentAfterLookupGoesOnlyToTheOriginalParent(_ review: Review) async throws {
        try await runAmendedCall(review, allowanceAboveWindow: nil)
    }

    @Test(arguments: [Review.ordinary, .continuingTeam], [11, 12])
    func anAmendmentDoesNotRenewOrDropTheTaskAllowance(_ review: Review, _ allowance: Int) async throws {
        try await runAmendedCall(review, allowanceAboveWindow: allowance)
    }

    private func runAmendedCall(_ review: Review, allowanceAboveWindow allowance: Int?) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let window = 16_384
        let model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id, contextLength: window)
        try await store.update { state in
            state.app.cloudConnections = [connection]
            state.app.models = [model]
            state.app.settings.defaultModelID = model.id
            state.revise()
        }
        let initial = await store.snapshot()
        try service.host.saveAPIKey("fixture-only", for: initial.keyFiles(for: connection).id(for: model))
        let route = try #require(ChatModelRoute(model, in: initial.app))
        let workspace = try #require(initial.workspaceID)
        let preference = initial.app.settings.preferenceRevision
        let question = "Prepare a note for the exhibition."
        let amendment = "Mention the new courtyard XY74."
        var selection = TurnSelection(revision: try #require(initial.contextRevision))
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = preference
        selection.executionTokenLimit = allowance.map { window + $0 }
        if review != .ordinary {
            selection.lookup = true
            selection.subagents = true
            selection.sharedSubagentInput = SharedSubagentInput(question, continuing: review == .continuingTeam)
        }
        let input = NewMessage(text: question, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: review == .ordinary && allowance == nil ? nil : selection, expectedRoute: route, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        // Planning on a metered team reserves an extra window for its
        // parent. Exercise the last-window boundary with a parent draft.
        let firstCall = UUID()
        let purpose: ContextPurpose = allowance == nil ? .lookup : .reply
        try await store.update { state in
            try state.reserveCall(firstCall, for: claim, purpose: purpose, modelID: model.id)
            state.context.calls[firstCall]?.dispatchedAt = .now
            state.revise()
        }
        @Sendable func submit(approved: Bool) async throws {
            let request = ChatFollowUpRequest(workspaceID: workspace, chatID: f.chat.id, taskID: claim.run.id,
                originMessageID: claim.origin, attemptID: claim.owner.attemptID, requestID: UUID(), mode: .steer,
                text: amendment, expectedRoute: route, approveCloud: approved, cloudPreferenceRevision: preference)
            _ = try await service.followUp(in: f.chat.id, input: request, deviceID: f.peer)
        }
        await #expect(throws: (any Error).self) { try await submit(approved: false) }
        if review == .oneShotTeam {
            await #expect(throws: (any Error).self) { try await submit(approved: true) }
            #expect(await store.snapshot().context.requests[claim.run.id]?.steering.sequence == 0)
            return
        }
        try await submit(approved: true)
        let parent = try #require(await store.snapshot().context.requests[claim.run.id])
        #expect(!parent.permitsSubagents && parent.steering.entries.map(\.text) == [amendment])
        if let allowance {
            try #require(parent.selection?.executionTokenLimit == window + allowance)
            var altered = parent
            altered.selection?.executionTokenLimit = nil
            #expect(!altered.permitsCloudFollowUp(contextRevision: initial.contextRevision))
            altered.selection?.executionTokenLimit = 2 * window
            #expect(!altered.permitsCloudFollowUp(contextRevision: initial.contextRevision))
            // An unresolved delivery still occupies its entire window.
            await #expect(throws: ExecutionBudgetExceeded.self) {
                try await store.update { state in
                    try state.reserveCall(UUID(), for: claim, purpose: .reply, modelID: model.id)
                }
            }
        }
        try await store.update { state in
            let old = CallResult(id: firstCall, output: .init(text: "Obsolete VX88", inputTokens: 9, outputTokens: 3))
            let first = state.receive(old, for: claim.owner)
            let duplicate = state.receive(old, for: claim.owner)
            try #require(first && !duplicate)
            state.revise()
        }
        await #expect(throws: (any Error).self) {
            try await store.update { state in
                let child = SubagentDispatch(id: UUID(), round: 1, digest: String(repeating: "a", count: 64))
                try state.reserveCall(UUID(), for: claim, purpose: .lookup, modelID: model.id, subagent: child)
            }
        }
        let answer = "A note about the courtyard XY74."
        let client = ModelClient(exchange: { outgoing in
            let body = String(decoding: try #require(outgoing.httpBody), as: UTF8.self)
            let unreceived = await store.snapshot().context.calls.values.filter { $0.receivedAt == nil }
            try #require(unreceived.count == 1)
            let call = try #require(unreceived.first)
            try #require(call.modelID == model.id && call.taskID == claim.run.id && call.subagent == nil)
            try #require(body.contains(question) && body.contains(amendment) && !body.contains("VX88"))
            let reply = call.purpose == .lookup ? #"{"action":"answer"}"# : answer
            let json: [String: Any] = ["status": "completed", "output": [["type": "message", "role": "assistant",
                "content": [["type": "output_text", "text": reply]]]], "usage": ["input_tokens": 19, "output_tokens": 4]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: json))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        if let allowance {
            // Twelve confirmed tokens from the obsolete draft have already
            // been spent. Try the same amended primary call on either side
            // of the exact reservation boundary, including its dispatch gate.
            let state = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
            let registry = ComponentRegistry(workspace: service.host.directory)
            let pin = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
            var turn = try await TurnSession(pin, latest: { state }, work: claim.run, model: model,
                                             registry: registry, base: base)
            let plan = try turn.plan(.reply, model: model).incorporating(pin.steering, model: model)
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            if allowance == 11 {
                await #expect(throws: ExecutionBudgetExceeded.self) { try await gateway.invoke(policy) }
            } else {
                let result = try await gateway.invoke(policy)
                try #require(result.output.text == answer)
                try await gateway.account(result, owner: claim.owner)
            }
            let final = await store.snapshot()
            let charged = final.context.calls.values.filter { $0.taskID == claim.run.id }
            #expect(charged.allSatisfy { $0.executionTokenReservation == window && $0.receivedAt != nil })
            #expect(charged.count == (allowance == 11 ? 1 : 2))
            #expect(final.app.metrics.requests == charged.count)
            #expect(final.chatState(for: f.peer).chatFollowUps.first?.status == (allowance == 11 ? .received : .applied))
            return
        }
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: .init(workspace: service.host.directory), useLoop: true).run()
        try #require(result == .completed)
        let restored = try await AidesService(host: service.host)
        let final = await restored.store.snapshot()
        #expect(final.app.chats.first?.messages.last?.text == answer)
        #expect(final.chatState(for: f.peer).chatFollowUps.first?.status == .applied)
        #expect(final.context.calls.values.allSatisfy { $0.receivedAt != nil && $0.subagent == nil })
        #expect(final.app.metrics.requests == final.context.calls.count)
    }

    enum Moment: CaseIterable, Sendable {
        case pending, decided, dispatched, interrupted
        var sent: Bool { self == .dispatched || self == .interrupted }
    }

    #if DEBUG
    private actor OfflineSearch: WebAccess {
        let duringDispatch: @Sendable () async throws -> Void
        private(set) var dispatches = 0

        init(duringDispatch: @escaping @Sendable () async throws -> Void) {
            self.duringDispatch = duringDispatch
        }

        func search(query: String) async throws -> [WebHit] {
            dispatches += 1
            try #require(query == "museum fixture" && dispatches == 1)
            try await duringDispatch()
            return [.init(title: "Museum fixture", url: "https://example.org/fixture", snippet: "Catalogue LY82")]
        }

        func open(url: String, offset: Int) throws -> WebPage {
            dispatches += 1
            throw WebAccessError.denied
        }
    }

    enum Timing: CaseIterable, Sendable { case beforeProposal, duringReview, duringDispatch }

    @Test(arguments: Timing.allCases)
    func liveAmendmentPreservesExactlyOneAccountingTrail(_ timing: Timing) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let service = f.service
        let chat = ContinuityConversation(fixture: f)
        let pairing = try await service.pair(code: service.host.createInvite(), name: "Observer")
        let claim = try await chat.submit("Find the museum catalogue.", peer: true)
        let task = claim.run.id
        let reviewer = PairedReviewClient(service, workspace: claim.owner.workspaceID, pairing: pairing)
        let amendment = timing == .beforeProposal ? "Check the public catalogue before answering." :
            "Stop searching. Write a caption for the museum."
        let answer = "A quiet morning at the museum."
        let current = await service.store.snapshot()
        let route = try #require(ChatModelRoute(f.model, in: current.app))
        let request = ChatFollowUpRequest(workspaceID: claim.owner.workspaceID, chatID: f.chat.id, taskID: task,
            originMessageID: claim.origin, attemptID: claim.owner.attemptID, requestID: UUID(), mode: .steer,
            text: amendment, expectedRoute: route, approveCloud: false)
        @Sendable func amend() async throws {
            _ = try await WorkspaceSession.$current.withValue(reviewer.session) {
                try await service.followUp(in: f.chat.id, input: request, deviceID: reviewer.id)
            }
        }
        let web = OfflineSearch {
            if timing == .duringDispatch { try await amend() }
        }
        if timing == .beforeProposal { try await amend() }
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: chat.registry, useLoop: true, web: web)
        let job = Task {
            await ModelClient.$stubReceiver.withValue({ request in
                let text: String
                let hasEvidence = request.context.blocks.contains { $0.text.contains("Catalogue LY82") }
                if request.requiresCompleteOutput {
                    text = #"{"action":"answer"}"#
                } else if request.context.userUpdates.isEmpty || (timing == .beforeProposal && !hasEvidence) {
                    text = #"{"action":"search_web","query":"museum fixture"}"#
                } else {
                    try #require(request.context.userUpdates == [amendment])
                    #expect(hasEvidence == (timing == .beforeProposal))
                    text = answer
                }
                return ModelOutput(text: text, inputTokens: 22, outputTokens: 4)
            }) { await runtime.run() }
        }
        do {
            let (prompt, proof) = try await reviewer.pending(task)
            try #require(prompt.requester == f.peer && prompt.offer.host == f.owner)
            if timing == .duringReview {
                try await amend()
                await reviewer.reject(task, prompt: prompt.id, proof: proof)
            } else {
                try await reviewer.decide(prompt, proof: proof, allow: true)
            }
            let deadline = ContinuousClock.now + .seconds(8)
            while await service.store.snapshot().runs.first?.status == .running {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(await job.value == .completed)
        } catch {
            job.cancel()
            _ = await job.value
            throw error
        }
        let final = await service.store.snapshot()
        let run = try #require(final.runs.first { $0.id == task })
        #expect(run.hostReview?.status == (timing == .duringReview ? .expired : .returned))
        #expect(run.hostReview?.sequence == (timing == .beforeProposal ? 1 : 0))
        #expect(await web.dispatches == (timing == .duringReview ? 0 : 1))
        let replies = try #require(final.app.chats.first?.messages.filter { $0.role == .assistant })
        try #require(replies.count == 1)
        #expect(replies[0].text.hasPrefix(answer))
        #expect(replies[0].text.contains("https://example.org/fixture") == (timing == .beforeProposal))
        #expect(final.chatState(for: f.peer).chatFollowUps.first?.status == .applied)
        #expect(final.context.calls.values.allSatisfy { $0.attemptID == claim.owner.attemptID && $0.receivedAt != nil })
        #expect(final.context.traces[task]?.calls == final.app.metrics.requests)
        #expect(final.context.traces[task]?.inputTokens == final.app.metrics.inputTokens)
    }
    #endif

    @Test(arguments: Moment.allCases)
    func amendmentExpiresAnUnsentApprovalButPreservesItsDispatchFence(_ moment: Moment) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let service = f.service
        let reviewer = try await service.pair(code: service.host.createInvite(), name: "Reviewer")
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.submit("Check the public catalogue.", peer: true)
        let task = parent.run.id
        let session = WorkspaceSession(workspace: parent.owner.workspaceID, device: reviewer.deviceID,
                                       credential: AidesServer.Host.digest(reviewer.token))
        let plan = try await chat.plan(parent)
        let previous = DispatchPolicy(claim: parent, model: f.model, plan: plan, registry: chat.registry)
        let offer = try #require(await service.store.snapshot().context.requests[task]?.ordinaryHostOffer)
        let access = try #require(AgentToolAccess(ordinary: offer))
        let action = try AgentHostAction(#"{"action":"search_web","query":"fixture catalogue"}"#, access: access)
        let request = AgentActionPrompt(task: task, action: action.kind.rawValue, value: action.value,
                                        offset: nil, offer: offer, modelID: f.model.id, attempt: parent.owner.attemptID)
        let call = UUID()
        let prompt = try await service.store.update { state in
            try previous.validate(state)
            try state.reserveCall(call, for: parent, purpose: .reply, modelID: f.model.id)
            state.context.calls[call]?.dispatchedAt = .now
            let reply = CallResult(id: call, output: .init(text: "Synthetic proposal", inputTokens: 19, outputTokens: 5))
            let received = state.receive(reply, for: parent.owner)
            try #require(received)
            let prompt = try state.beginHostReview(request, owner: parent.owner, call: call, action: action)
            if moment != .pending {
                try state.recordHostDecision(prompt, owner: parent.owner, reviewer: session, allow: true)
            }
            if moment.sent { try state.decideHostReview(prompt, owner: parent.owner, allow: true) }
            state.revise()
            return prompt
        }
        #expect(prompt.requester == f.peer && prompt.offer.host == f.owner)
        _ = try await f.sendFollowUp(to: parent, mode: .queue, "Another note.")
        let queued = await service.store.snapshot()
        let before = try #require(queued.runs.first { $0.id == task }?.hostReview)
        #expect(before.status == (moment.sent ? .dispatching : .pending))
        if moment == .interrupted {
            let reboot = try await AidesService(host: service.host)
            let restored = await reboot.store.snapshot()
            let run = try #require(restored.runs.first { $0.id == task })
            try #require(run.status == .waiting && run.hostReview?.status == .unknown)
            let current = restored.chatState(for: f.owner)
            let summary = try #require(current.tasks.first { $0.id == task })
            #expect(summary.followUpModes == [.queue])
            let route = try #require(ChatModelRoute(f.model, in: current))
            let request = ChatFollowUpRequest(workspaceID: parent.owner.workspaceID, chatID: f.chat.id, taskID: task,
                originMessageID: parent.origin, attemptID: summary.followUpAttemptID, requestID: UUID(), mode: .steer,
                text: "Please continue.", expectedRoute: route, approveCloud: false)
            await #expect(throws: (any Error).self) {
                try await reboot.followUp(in: f.chat.id, input: request, deviceID: f.owner)
            }
            await #expect(throws: (any Error).self) { try await reboot.resumeTask(task, deviceID: f.owner) }
            #expect(await reboot.store.snapshot().context.requests[task]?.steering.sequence == 0)
            return
        }

        _ = try await f.sendFollowUp(to: parent, mode: .steer, "Stop searching. Summarize only.", by: f.owner)
        let live = await service.store.snapshot()
        #expect(throws: SteeringChanged.self) { try previous.validate(live) }
        let review = try #require(live.runs.first { $0.id == task }?.hostReview)
        #expect(review.id == prompt.id && review.sequence == 0)
        #expect(live.context.requests[task]?.steering.sequence == 2)
        #expect(live.context.calls[call]?.receivedAt != nil && live.app.metrics.requests == 1)
        await #expect(throws: (any Error).self) {
            try await service.store.update { state in
                try state.decideHostReview(prompt, owner: parent.owner, allow: true)
            }
        }
        let receipt = AgentToolReceipt(action: prompt.action, text: "Synthetic delayed receipt")
        if moment == .dispatched {
            #expect(review.status == .dispatching)
            try await service.store.update { state in
                try state.finishHostReview(prompt, owner: parent.owner, receipt: receipt)
                state.revise()
            }
        } else {
            #expect(review.status == .expired && live.context.requests[task]?.hostActionAttempt == nil)
        }
        // A second response cannot mutate a returned or expired action.
        await #expect(throws: (any Error).self) {
            try await service.store.update { state in
                try state.finishHostReview(prompt, owner: parent.owner, receipt: receipt)
            }
        }
        let disk = try #require(try StateStore<ServerState>.readExisting(directory: service.host.directory))
        let record = try #require(disk.runs.first { $0.id == task }?.hostReview)
        #expect(record.status == (moment == .dispatched ? .returned : .expired))
        let expectedDigest = moment == .dispatched ? try receipt.fingerprint() : nil
        #expect(record.resultDigest == expectedDigest)
        #expect(disk.app.chats.first?.messages.contains { $0.role == .assistant } == false)
    }
}
