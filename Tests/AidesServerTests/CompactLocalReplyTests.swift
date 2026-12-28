import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CompactLocalReplyTests {
    @Test(arguments: [OperationReviewerModel.qwen4B, .qwen9B])
    func shortTextThroughTheHost(_ variant: OperationReviewerModel) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root: f.root, store: store)
        let model = try #require(await store.snapshot().app.models.first { $0.model == variant.rawValue && $0.canRun })
        let text = "用两句话给晨练小组写一封感谢信。"
        let send = NewMessage(text: text, modelID: model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await f.service.message(in: f.chat.id, input: send, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, emit in
                #expect(request.context.currentMessage.text == text)
                #expect(request.prefersDirectLocalResponse == (variant == .qwen4B))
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
