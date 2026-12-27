import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct SteeringPreviewTests {
    @Test(arguments: ["correction", "queue", "question", "progress"])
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
                    if scenario == "correction" {
                        #expect(receipt.status == .received && receipt.replacesDraft == true)
                        #expect(accepted.steeringSequence == receipt.sequence)
                        #expect(accepted.text.isEmpty && accepted.attemptID != before.attemptID)
                        #expect(late.text.isEmpty && late.attemptID == accepted.attemptID)
                        #expect((accepted.streamGeneration ?? -1) > (before.streamGeneration ?? -1))
                    } else {
                        #expect(receipt.replacesDraft != true)
                        #expect(accepted.attemptID == before.attemptID && accepted.text == before.text)
                        #expect(late.attemptID == before.attemptID && late.text == "Welcome, four guests!")
                    }
                    output = "Welcome, four guests!"
                } else if scenario == "question" {
                    #expect(request.context.currentMessage.text == "How long is an hour?")
                    output = "Sixty minutes."
                } else {
                    #expect(scenario == "correction" && request.context.userUpdates == [update])
                    await emit("Welcome, seven guests!")
                    let fresh = try await preview()
                    #expect(fresh.text == "Welcome, seven guests!" && fresh.steeringSequence == 1)
                    // A late duplicate acknowledgment cannot clear the replacement.
                    await notifications.supersede(claim.owner, through: 1)
                    #expect(try await preview().attemptID == fresh.attemptID)
                    output = "Welcome, seven guests!"
                }
                return ModelOutput(text: output, inputTokens: 10, outputTokens: 5)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: notifications,
            registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        try #require(result == .completed)
        let state = await store.snapshot()
        let expected = ["correction", "question"].contains(scenario) ? 2 : 1
        let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.purpose == .reply }
        #expect(steps.withLock { $0 } == expected && calls.count == expected)
        #expect(calls.allSatisfy { $0.receivedAt != nil })
        let answer = state.app.chats.first { $0.id == f.chat.id }?.messages.first { $0.id == claim.run.id }
        #expect(answer?.text == (scenario == "correction" ? "Welcome, seven guests!" : "Welcome, four guests!"))
    }
}
