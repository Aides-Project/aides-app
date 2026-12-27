import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct ProgressSubjectTests {
    // Inject a paired-device question into the live stream. Only token
    // generation is simulated. A wrong status receipt must not end the draft.
    @Test(arguments: [
        ("插问：", "上个任务完成了吗？", false),
        ("Side question: ", "What is the previous task's status?", false),
        ("插问：", "当前任务完成了吗？", true),
        ("插问：", "当前任务的进度如何？", true),
        ("Quick question: ", "What is the status of this task?", true),
        ("Side question: ", "What is the current task's status?", true)
    ])
    func liveProgressBelongsOnlyToTheRunningTask(_ prefix: String, _ question: String, _ current: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let store = service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = "Draft a greeting for the choir."
        let main = "Welcome, singers!"
        let separate = "I have no record of the earlier task."
        let input = NewMessage(text: goal, modelID: model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await store.claimQueuedReply())
        let calls = Mutex<[String]>([])
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                let message = request.context.currentMessage.text
                let first = calls.withLock { $0.append(message); return $0.count == 1 }
                #expect(request.context.userUpdates.isEmpty)
                if first {
                    let draft = try #require(request.localDraft)
                    await emit("Welcome, ")
                    let ack = try await f.sendFollowUp(to: claim, mode: .steer, prefix + question)
                    #expect((ack.answer != nil) == current)
                    #expect(ack.status == (current ? .applied : .received))
                    #expect(ack.replacesDraft != true && !draft.isSuperseded)
                    let pin = try #require(await store.snapshot().context.requests[claim.run.id])
                    #expect(pin.steering == SteeringSnapshot())
                    #expect(pin.pendingQuestion?.questionText == (current ? nil : question))
                } else {
                    #expect(!current && message == question)
                    #expect(request.context.history.isEmpty && request.context.blocks.isEmpty)
                }
                return ModelOutput(text: first ? main : separate, inputTokens: 15, outputTokens: 5)
            })
        let gateway = ModelGateway(host: service.host, store: store, chatGPT: service.chatGPT,
                                   localModels: library.library, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: service.jobs.notifications,
            registry: .init(workspace: service.host.directory), useLoop: true).run()
        try #require(result == .completed)
        let state = await store.snapshot()
        let receipt = try #require(state.chatState(for: f.peer).chatFollowUps.first)
        #expect(receipt.status == .applied && receipt.answer != nil)
        #expect(current ? receipt.continued == nil : receipt.continued == true && receipt.answer == separate)
        #expect(calls.withLock { $0 } == (current ? [goal] : [goal, question]))
        #expect(state.app.chats.first?.messages.last?.text == main)
    }

    @Test(arguments: [
        ("插问：付款完成了吗？继续清单，", "改用中文。"),
        ("Quick question: What is the parcel status? Then resume the outline, ", "keep it brief.")
    ])
    func aDifferentSubjectKeepsBothTheQuestionAndTheAmendment(_ prefix: String, _ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let claim = try await ContinuityConversation(fixture: f).submit("Draft an outline.")
        let receipt = try await f.sendFollowUp(to: claim, mode: .steer, prefix + change)
        let pin = try #require(await f.service.store.snapshot().context.requests[claim.run.id])
        #expect(receipt.answer == nil && receipt.status == .received)
        #expect(pin.pendingQuestion != nil)
        #expect(pin.steering.entries.map(\.text) == [change])
    }
}
