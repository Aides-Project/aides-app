#if canImport(FoundationModels)
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import FoundationModels
import Synchronization
import Testing

/// Optional observation only. This uses an already available Apple model with
/// the assembled text, not the product's MLX weights or an answer-key prompt.
struct FollowUpObservationTests {
    @Test(.enabled(if:ProcessInfo.processInfo.environment["AIDES_FOLLOW_UP_OBSERVE"] == "1"),
          arguments:[ChatFollowUpMode.queue, .steer])
    func onDevice(_ mode: ChatFollowUpMode) async throws {
        guard #available(macOS 27.0, *) else {
            Issue.record("This observation requires Foundation Models on macOS 27 or later.")
            return
        }
        guard case .available = SystemLanguageModel.default.availability else {
            Issue.record("Observation unavailable. No models were installed.")
            return
        }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root,store:store)
        let profile = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = "The east gate is BY27 and the west gate is KC56. Return only the code for the east gate."
        let update = mode == .queue ? "Now give only the code for the west gate."
            : "Correction. I need the code for the west gate instead. Output the code only."
        let input = NewMessage(text:goal,modelID:profile.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,requestID:UUID())
        _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let calls = Mutex(0)
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request,_,_ in
                let body = try request.context.reviewableText()
                let step = calls.withLock { $0 += 1; return $0 }
                #expect(body.contains(goal))
                #expect(body.contains(update) == (step == 2))
                if step == 1 { try await f.sendFollowUp(to:parent,mode:mode,update) }
                let session = LanguageModelSession(model:.default)
                let start = Date()
                let options = GenerationOptions(samplingMode:.greedy,maximumResponseTokens:64)
                let reply = try await session.respond(to:body,options:options).content
                let value = reply.trimmingCharacters(in:.whitespacesAndNewlines)
                let expected = step == 1 ? "BY27" : "KC56"
                let other = step == 1 ? "KC56" : "BY27"
                print("Apple observation mode=\(mode) call=\(step) ms=\(Int(Date().timeIntervalSince(start)*1000)) exact=\(value == expected) hasTarget=\(value.contains(expected)) hasOther=\(value.contains(other))")
                return ModelOutput(text:reply,inputTokens:nil,outputTokens:nil)
            })
        let gateway = ModelGateway(host:f.service.host,store:store,chatGPT:f.service.chatGPT,
                                   localModels:library.library,client:client)
        func execute(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),
                               registry:.init(workspace:f.service.host.directory),useLoop:true).run()
        }
        try #require(await execute(parent) == .completed)
        if mode == .queue {
            let child = try #require(try await store.claimQueuedReply())
            try #require(await execute(child) == .completed)
        }
        let state = await store.snapshot()
        let replies = try #require(state.app.chats.first?.messages.filter { $0.role == .assistant })
        #expect(replies.count == (mode == .queue ? 2 : 1))
        #expect(calls.withLock { $0 } == 2)
        let value = try #require(replies.last?.text).trimmingCharacters(in:.whitespacesAndNewlines)
        print("Apple observation mode=\(mode) deliveredExact=\(value == "KC56")")
    }
}
#endif
