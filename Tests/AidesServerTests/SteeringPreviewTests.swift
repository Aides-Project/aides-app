import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct SteeringPreviewTests {
    @Test(arguments: ["correction", "earlyEnd", "beforeText", "limitRace", "length", "missingUsage", "stop", "queue", "question", "progress"])
    func previewTracksTheAcceptedMainRequest(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = "Write an invitation for four guests."
        let update = "Correction: invite seven guests instead."
        let input = NewMessage(text: goal, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let notifications = f.service.jobs.notifications
        let replaces = ["correction", "earlyEnd", "beforeText", "limitRace", "missingUsage", "stop"].contains(scenario)
        let steps = Mutex(0)
        @Sendable func preview() async throws -> ReplyPreview {
            let current = try await notifications.preview(after: UUID(), byteCount: 0)
            return try #require(current.preview)
        }
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                let step = steps.withLock { $0 += 1; return $0 }
                let output: String
                if step == 1 {
                    try #require(request.context.currentMessage.text == goal)
                    let draft = try #require(request.localDraft)
                    #expect(!draft.isSuperseded)
                    if scenario == "length" {
                        throw StoppedLocalDraft(inputTokens: 11, outputTokens: 19, reachedLimit: true)
                    }
                    if scenario == "beforeText" || scenario == "limitRace" {
                        let receipt = try await f.sendFollowUp(to: claim, mode: .steer, update)
                        try #require(receipt.replacesDraft == true && draft.isSuperseded)
                        #expect(!Task.isCancelled)
                        throw StoppedLocalDraft(inputTokens: 11, outputTokens: 2, reachedLimit: scenario == "limitRace")
                    }
                    await emit("Welcome, ")
                    let before = try await preview()
                    #expect(before.text == "Welcome, ")
                    let text: String = switch scenario {
                    case "question": "Side question: How long is an hour?"
                    case "progress": "目前到哪一步了？"
                    default: update
                    }
                    let receipt = try await f.sendFollowUp(to: claim, mode: scenario == "queue" ? .queue : .steer, text)
                    let accepted = try await preview()
                    await emit("four guests!")
                    let late = try await preview()
                    #expect(accepted.ownerAttemptID == before.ownerAttemptID && late.ownerAttemptID == before.ownerAttemptID)
                    #expect(draft.isSuperseded == replaces)
                    if replaces {
                        #expect(receipt.status == .received && receipt.replacesDraft == true)
                        #expect(accepted.steeringSequence == receipt.sequence)
                        #expect(accepted.text.isEmpty && accepted.attemptID != before.attemptID)
                        #expect(late.text.isEmpty && late.attemptID == accepted.attemptID)
                        #expect((accepted.streamGeneration ?? -1) > (before.streamGeneration ?? -1))
                        if scenario == "stop" {
                            _ = try await f.service.cancelTask(claim.run.id, deviceID: f.owner)
                            throw CancellationError()
                        }
                        if scenario == "missingUsage" { throw CancellationError() }
                        if scenario == "earlyEnd" {
                            // A local token worker ended with usage, never an answer.
                            #expect(!Task.isCancelled)
                            throw StoppedLocalDraft(inputTokens: 11, outputTokens: 2, reachedLimit: false)
                        }
                    } else {
                        #expect(receipt.replacesDraft != true)
                        #expect(accepted.attemptID == before.attemptID && accepted.text == before.text)
                        #expect(late.attemptID == before.attemptID && late.text == "Welcome, four guests!")
                    }
                    output = "Welcome, four guests!"
                } else if scenario == "question" {
                    #expect(request.localDraft == nil)
                    #expect(request.context.currentMessage.text == "How long is an hour?")
                    output = "Sixty minutes."
                } else {
                    #expect(replaces && request.context.userUpdates == [update])
                    let applied = await store.snapshot().chatState(for: f.peer).chatFollowUps.first
                    #expect(applied?.status == .applied)
                    await emit("Welcome, seven guests!")
                    let fresh = try await preview()
                    #expect(fresh.text == "Welcome, seven guests!" && fresh.steeringSequence == 1)
                    // A late duplicate acknowledgment cannot clear the replacement.
                    await notifications.supersede(claim.owner, through: 1)
                    #expect(request.localDraft?.isSuperseded != true)
                    #expect(try await preview().attemptID == fresh.attemptID)
                    output = "Welcome, seven guests!"
                }
                return ModelOutput(text: output, inputTokens: 10, outputTokens: 5)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: notifications,
            registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        let state = await store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.purpose == .reply }
        let answer = state.app.chats.first { $0.id == f.chat.id }?.messages.first { $0.id == claim.run.id }
        if scenario == "length" {
            #expect(result == .failed && answer == nil)
            #expect(calls.count == 1 && calls.first?.receivedAt != nil)
            #expect(state.app.metrics.requests == 1 && state.app.metrics.inputTokens == 11)
            #expect(state.app.metrics.outputTokens == 19)
            return
        }
        if scenario == "missingUsage" || scenario == "stop" {
            #expect(result == (scenario == "stop" ? .cancelled : .waiting))
            #expect(calls.count == 1 && calls.first?.receivedAt == nil)
            #expect(answer == nil && state.context.requests[claim.run.id]?.steeredReplyID == nil)
            return
        }
        try #require(result == .completed)
        let expected = replaces || scenario == "question" ? 2 : 1
        #expect(steps.withLock { $0 } == expected && calls.count == expected)
        #expect(calls.allSatisfy { $0.receivedAt != nil })
        #expect(answer?.text == (replaces ? "Welcome, seven guests!" : "Welcome, four guests!"))
        if ["earlyEnd", "beforeText", "limitRace"].contains(scenario) {
            let final = try #require(state.context.requests[claim.run.id]?.steeredReplyID)
            #expect(state.context.calls[final]?.outputTokens == 5)
            #expect(state.context.traces[claim.run.id]?.calls == 2)
            #expect(state.context.traces[claim.run.id]?.inputTokens == 21)
            #expect(state.app.metrics.requests == 2 && state.app.metrics.outputTokens == 7)
            #expect(!state.hasReplySlot(claim.run.id))
        }
    }

    @Test func onlyTheCurrentEligibleDraftCanStopEvenBeforeFirstText() async throws {
        let owner = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
        let other = AttemptToken(workspaceID: owner.workspaceID, taskID: owner.taskID, attemptID: UUID())
        let notifications = ReplyNotifications()
        await notifications.begin(owner, chatID: UUID(), origin: UUID())
        let hidden = LocalReplyDraft()
        _ = try await notifications.openStream(owner, localDraft: hidden)
        await notifications.supersede(owner, through: 1)
        #expect(hidden.isSuperseded)
        let active = LocalReplyDraft()
        let stream = try await notifications.openStream(owner, steeringSequence: 1, localDraft: active)
        try #require(await notifications.append("Ready", owner: owner, stream: stream))
        await notifications.supersede(other, through: 2)
        await notifications.supersede(owner, through: 1)
        #expect(!active.isSuperseded)
        await notifications.supersede(owner, through: 2)
        #expect(active.isSuperseded && hidden.isSuperseded)
        await notifications.end(owner, status: .completed)
    }
}
