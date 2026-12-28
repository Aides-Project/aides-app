import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct CompactLocalReplyTests {
    @Test func onlyPlainBriefExchangesAreCandidates() throws {
        func plan(_ text: String, _ purpose: ContextPurpose = .reply, _ messages: Int = 0) -> ContextPlan {
            let history = (0..<messages).map {
                ModelMessage(role: $0.isMultiple(of: 2) ? .user : .assistant, text: "Short message.")
            }
            return .init(purpose: purpose, input: .init(applicationInstructions: "Test", history: history,
                currentMessage: .init(role: .user, text: text)), trace: .init())
        }
        let variant = OperationReviewerModel.qwen4B.rawValue
        for ask in ["Polish my opening sentence.", "What was the agreed date?", "这本书的原名呢？"] {
            #expect(plan(ask,.reply,2).prefersDirectLocalResponse(for: variant))
            #expect(!plan(ask,.reply,4).prefersDirectLocalResponse(for: variant))
            #expect(!plan(ask,.lookup).prefersDirectLocalResponse(for: variant))
            #expect(!plan(ask).prefersDirectLocalResponse(for: "unknown"))
        }
        for ask in ["如果船班晚点，备选路线能否赶上？", "If both passes expire, which route remains?",
                    "Compute 41 × 31.", "12 除以 3 是多少？", "What can we do? Explain the alternatives.",
                    "写一下5月11日和5月18日隔了几天。", "写一条消息，7月5日的时刻需换算成当地时间。",
                    "Write a reminder for May 25, converting 14:30 UTC to Tokyo time.",
                    "Write a report comparing November 1 with November 9.",
                    "Write about the difference between 13:20 and 19:10.", "写一下10点30分提前半小时的结果。",
                    "Write an email for May 21 if booth Z3 is available.",
                    "写一封信，7月6日改到7月8日。", "Write a note for June 3 but remove room 402.",
                    "写个通知，删除6月9日的姓名。", "根据“6月19日到场”写一份通知。",
                    "Draft a memo computing 15 days after July 3.", "Write an estimate for 14:30 plus 70 minutes.",
                    "请写出9月2日距离15天后是星期几。", "Write an invite for 7 July and 12 August.",
                    "Draft the net total of 28 and 51.", "请写一段，比较14:30和16:20哪趟车先到。",
                    "Test these conditions.\nA: ...\nB: ...", String(repeating: "long composition ", count: 24)] {
            #expect(!plan(ask).prefersDirectLocalResponse(for: variant))
        }
        let changed = try plan("Draft a note.").input.addingUserUpdates(["Use the later time."])
        #expect(!ContextPlan(purpose: .reply, input: changed, trace: .init()).prefersDirectLocalResponse(for: variant))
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
