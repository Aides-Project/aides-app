import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

extension OperationFixture {
    /// Use exactly the target advertised to the submitting peer. No model or
    /// authorization state is changed to manufacture a successful follow-up.
    @discardableResult
    func sendFollowUp(to parent: ClaimedReply, mode: ChatFollowUpMode, _ text: String,
                      by author: UUID? = nil) async throws -> ChatFollowUp {
        let device = author ?? peer
        let snapshot = await service.store.snapshot()
        let state = snapshot.chatState(for: device)
        let run = try #require(state.tasks.first { $0.id == parent.run.id })
        let profile = try #require(state.models.first { $0.id == run.modelID })
        let route = try #require(ChatModelRoute(profile, in:state))
        let request = ChatFollowUpRequest(workspaceID:try #require(snapshot.workspaceID), chatID:chat.id, taskID:run.id,
            originMessageID:parent.origin, attemptID:run.followUpAttemptID, requestID:UUID(),
            mode:mode, text:text, expectedRoute:route, approveCloud:false)
        let result = try await service.followUp(in:chat.id, input:request, deviceID:device)
        let receipt = try #require(result.chatFollowUps.first { $0.taskID == run.id && $0.text == text })
        #expect(receipt.mode == mode && receipt.originMessageID == parent.origin)
        #expect((receipt.queuedTaskID != nil) == (mode == .queue))
        let retry = try await service.followUp(in:chat.id, input:request, deviceID:device)
        #expect(retry.chatFollowUps.filter { $0.taskID == run.id && $0.text == text } == [receipt])
        return receipt
    }
}

/// Pause in the delivered model callback, after reservation and before commit.
/// Parent, queue, receipts, context fitting and response delivery are real.
struct FollowUpExecutionTests {
    @Test(arguments:[ChatFollowUpMode.queue, .steer])
    func ordinaryReplyDuringTwoPeerMessages(_ mode: ChatFollowUpMode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root, store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = "Write an original line about a river."
        let first = "Use a quiet tone. Follow-up MZ61."
        let last = "Keep the quiet tone. Add a bridge. Follow-up BV34."
        let mainAnswer = "River under a quiet bridge. XF87."
        let nextAnswer = "Quiet water. ZZ92."
        let input = NewMessage(text:goal, modelID:model.id, approveCloud:false,
            cloudPreferenceRevision:nil, computerObservation:nil, attachments:nil, toolkitResourceID:nil,
            toolkitMailAccountID:nil, requestID:UUID())
        _ = try await f.service.message(in:f.chat.id, input:input, deviceID:f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let calls = Mutex<[String]>([])
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _, _ in throw ModelExecutionError.unavailable },
            localGenerate:{ request, _, _ in
                let wire = try request.context.reviewableText()
                let step = calls.withLock { $0.append(wire); return $0.count }
                let answer: String
                if step == 1 {
                    #expect(wire.contains(goal) && !wire.contains(first) && !wire.contains(last))
                    let one = try await f.sendFollowUp(to:parent, mode:mode, first)
                    let two = try await f.sendFollowUp(to:parent, mode:mode, last, by:f.owner)
                    #expect(one.sequence == 1 && two.sequence == 2)
                    #expect(try await store.claimQueuedReply() == nil)
                    answer = mode == .queue ? mainAnswer : "STALE-OUTPUT"
                } else if mode == .steer {
                    #expect(request.context.currentMessage.text == goal)
                    let firstRange = try #require(wire.range(of:first))
                    let lastRange = try #require(wire.range(of:last))
                    #expect(firstRange.upperBound <= lastRange.lowerBound)
                    #expect(!wire.contains("STALE-OUTPUT"))
                    answer = mainAnswer
                } else if step == 2 {
                    #expect(request.context.currentMessage.text == first)
                    #expect(wire.contains(mainAnswer) && !wire.contains(last))
                    answer = nextAnswer
                } else {
                    #expect(request.context.currentMessage.text == last)
                    #expect(wire.contains(nextAnswer))
                    answer = "Final queue answer."
                }
                return ModelOutput(text:answer,inputTokens:60,outputTokens:10)
            })
        let gateway = ModelGateway(host:f.service.host,store:store,chatGPT:f.service.chatGPT,
                                   localModels:library.library,client:client)
        func run(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),
                               registry:.init(workspace:f.service.host.directory),useLoop:true).run()
        }
        try #require(await run(parent) == .completed)
        let after = await store.snapshot()
        let parentMessages = try #require(after.app.chats.first { $0.id == f.chat.id }?.messages)
        #expect(parentMessages.filter { $0.id == parent.run.id }.map(\.text) == [mainAnswer])
        #expect(!parentMessages.contains { $0.text == "STALE-OUTPUT" })
        let receipts = after.chatState(for:f.peer).chatFollowUps.filter { $0.taskID == parent.run.id }
        #expect(receipts.map(\.status) == (mode == .queue ? [.queued,.queued] : [.applied,.applied]))
        #expect(after.context.traces[parent.run.id]?.calls == (mode == .queue ? 1 : 2))
        if mode == .queue {
            for receipt in receipts {
                let child = try #require(try await store.claimQueuedReply())
                try #require(child.run.id == receipt.queuedTaskID)
                try #require(await run(child) == .completed)
            }
        }
        #expect(try await store.claimQueuedReply() == nil)
        let final = await store.snapshot()
        #expect(final.runs.count == (mode == .queue ? 3 : 1))
        #expect(final.runs.allSatisfy { $0.status == .completed })
        #expect(calls.withLock { $0.count } == (mode == .queue ? 3 : 2))
    }
}
