import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CompactLocalReplyTests {
    @Test func noPromptShapeOrThreadLengthForcesTheTemplate() {
        for ask in ["Reply only with OK.", "写一份五月三日的邀请函。", "Compute 41 × 31.", "如果船班晚点呢？"] {
            for count in [0, 2, 4] {
                let history = (0..<count).map {
                    ModelMessage(role: $0.isMultiple(of: 2) ? .user : .assistant, text: "Short message.")
                }
                let input = ModelContext(applicationInstructions: "Test", history: history,
                    currentMessage: .init(role: .user, text: ask))
                for purpose in [ContextPurpose.reply, .lookup] {
                    var plan = ContextPlan(purpose: purpose, input: input, trace: .init())
                    #expect(!plan.prefersDirectLocalResponse)
                    plan.verifiedReport = true
                    #expect(plan.prefersDirectLocalResponse == (purpose == .reply))
                    plan.unresolved = 1
                    #expect(!plan.prefersDirectLocalResponse)
                }
            }
        }
    }

    @Test(arguments: [OperationReviewerModel.qwen4B, .qwen9B], [
        "用两句话给晨练小组写一封感谢信。",
        "署名小涟，写一条通知，请大家于7月16日下午在展台集合。",
        "Draft a welcome note for 15 November at booth G24.",
        "Write an invitation for June 7 at 12:10, room 136.",
        "Draft a welcome note. On 23 August meet at scanner R27.",
        "请写一份通知，5月9日在北侧4号储物柜见面。",
        "Write a short reminder to meet at pier 18 on May 30 at 12:10."
    ])
    func shortTextThroughTheHost(_ variant: OperationReviewerModel, _ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.model == variant.rawValue && $0.canRun })
        let send = NewMessage(text: text, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: send, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                #expect(request.context.currentMessage.text == text)
                #expect(!request.prefersDirectLocalResponse)
                #expect(!request.greedyLocalDecoding && !request.requiresCompleteOutput)
                #expect(request.maxOutputTokens == 2048 && request.recordsLocalFailureUsage)
                await emit("Thanks for joining.")
                return ModelOutput(text: "Thanks for joining.", inputTokens: 242, outputTokens: 5)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library.library, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: f.service.jobs.notifications,
            registry: .init(workspace: f.service.host.directory), useLoop: true)
        #expect(await Task { await runtime.run() }.value == .completed)
        let state = await store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        #expect(calls.count == 1 && calls.first?.purpose == .reply)
    }
}
