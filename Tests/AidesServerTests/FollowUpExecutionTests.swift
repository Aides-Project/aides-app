import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import struct Vapor.Abort

extension OperationFixture {
    func expectFinalSlotConflict(_ parent: ClaimedReply, _ note: String) async throws {
        do {
            try await sendFollowUp(to:parent,mode:.steer,note)
            Issue.record("No generation slot remained, but the host accepted a new Steer.")
        } catch let failure as Abort {
            #expect(failure.status == .conflict)
        }
    }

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
    @Test(arguments:[false,true],[false,true])
    func sideQuestionHasItsOwnAnswerAndKeepsTheOriginalTask(_ duringReply: Bool, _ invalid: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root,store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = "请写一份三步观察清单，保留标签 BX17。"
        let side = "插问：18 加 16 等于多少？请先回答再继续清单。"
        let main = "BX17\n1. 看云。\n2. 记风向。\n3. 拍照。"
        let input = NewMessage(text:goal,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,requestID:UUID())
        _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        if !duringReply { try await f.sendFollowUp(to:parent,mode:.steer,side) }
        let calls = Mutex<[String]>([])
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request,_,emit in
                let body = try request.context.reviewableText()
                let question = body.contains("18 加 16")
                let step = calls.withLock { $0.append(question ? "interjection" : "original"); return $0.count }
                if duringReply && step == 1 {
                    await emit("BX17\n1. 看云。")
                    try await f.sendFollowUp(to:parent,mode:.steer,side)
                }
                if question {
                    #expect(!body.contains("BX17"))
                    let current = await store.snapshot().chatState(for:f.peer)
                    let item = try #require(current.chatFollowUps.first)
                    #expect(request.context.currentMessage.text == "18 加 16 等于多少？")
                    #expect(request.context.currentMessage.role == .user)
                    #expect(request.context.currentMessage.sourceMessageID == item.id)
                    #expect(request.context.history.isEmpty && request.context.attachments.isEmpty)
                    #expect(request.context.blocks.isEmpty && request.context.userUpdates.isEmpty)
                } else { #expect(body.contains(goal)) }
                let sideReply = invalid ? "34 [R1]" : "34"
                return ModelOutput(text:question ? sideReply : main,inputTokens:12,outputTokens:5)
            })
        let gateway = ModelGateway(host:f.service.host,store:store,chatGPT:f.service.chatGPT,
                                   localModels:library.library,client:client)
        let status = await AgentRuntime(parent,gateway:gateway,notifications:ReplyNotifications(),
                                        registry:.init(workspace:f.service.host.directory),useLoop:true).run()
        try #require(status == .completed)
        let state = await store.snapshot()
        let receipt = try #require(state.chatState(for:f.peer).chatFollowUps.first)
        #expect(receipt.taskID == parent.run.id && receipt.status == (invalid ? .unapplied : .applied))
        #expect(receipt.answer == (invalid ? nil : "34") && receipt.continued == true)
        #expect(state.runs.count == 1)
        #expect(state.app.chats.first?.messages.filter { $0.role == .assistant }.map(\.text) == [main])
        #expect(calls.withLock { $0 } == (duringReply ? ["original","interjection"] : ["interjection","original"]))
    }

    @Test func lastReplySlotRefusesAnUpdateWithoutDroppingTheTask() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root,store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let original = "Write a short poem about rain."
        let notes = ["Keep the first line short.", "Make the final line a question."]
        let input = NewMessage(text:original,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,requestID:UUID())
        _ = try await f.service.message(in:f.chat.id,input:input,deviceID:f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let calls = Mutex(0)
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request,_,_ in
                let index = calls.withLock { let n = $0; $0 += 1; return n }
                #expect(request.context.currentMessage.text == original)
                #expect(request.context.userUpdates == Array(notes.prefix(index)))
                if index == 0 {
                    try await f.sendFollowUp(to:parent,mode:.steer,notes[index])
                    return ModelOutput(text:"Stale draft",inputTokens:12,outputTokens:2)
                }
                try await f.expectFinalSlotConflict(parent,notes[1])
                return ModelOutput(text:"Rain.\nIs it still falling?",inputTokens:15,outputTokens:5)
            })
        let gateway = ModelGateway(host:f.service.host,store:store,chatGPT:f.service.chatGPT,
                                   localModels:library.library,client:client)
        func execute(_ claim: ClaimedReply) async -> WorkStatus {
            await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),
                               registry:.init(workspace:f.service.host.directory),useLoop:true).run()
        }
        try #require(await execute(parent) == .completed)
        #expect(calls.withLock { $0 } == OperationLimits.replies)
        #expect(try await store.claimQueuedReply() == nil)
        let final = await store.snapshot()
        #expect(final.runs.count == 1)
        #expect(final.app.chats.first?.messages.contains { $0.text == "Stale draft" } == false)
        #expect(final.app.chats.first?.messages.last?.text == "Rain.\nIs it still falling?")
        #expect(final.chatState(for:f.peer).chatFollowUps.map(\.status) == [.applied])
    }

    @Test(arguments:["queue", "steer", "steerThenQueue"])
    func ordinaryReplyDuringTwoPeerMessages(_ scenario: String) async throws {
        let mixed = scenario == "steerThenQueue"
        let mode: ChatFollowUpMode = scenario == "steer" ? .steer : .queue
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root, store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = mixed ? "Write a festival poster. Our entry pass is WP23." : "Write an original line about a river."
        let correction = "Correction. Use pass ZR91 instead. Keep the poster short."
        let first = mixed ? "Give only the final entry code." : "Continue from the previous answer in a quiet tone. Follow-up MZ61."
        let last = "Keep the quiet tone. Add a bridge. Follow-up BV34."
        // Only the user's correction supplies the final value. A predecessor
        // reply or transient preview cannot stand in for that source.
        let mainAnswer = mixed ? "Welcome to the festival. XF87." : "River under a quiet bridge. XF87."
        let nextAnswer = mixed ? "ZR91" : "Quiet water. ZZ92."
        let input = NewMessage(text:goal, modelID:model.id, approveCloud:false,
            cloudPreferenceRevision:nil, computerObservation:nil, attachments:nil, toolkitResourceID:nil,
            toolkitMailAccountID:nil, requestID:UUID())
        _ = try await f.service.message(in:f.chat.id, input:input, deviceID:f.owner)
        let parent = try #require(try await store.claimQueuedReply())
        let calls = Mutex<[String]>([])
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _, _ in throw ModelExecutionError.unavailable },
            localGenerate:{ request, _, emit in
                let wire = try request.context.reviewableText()
                let step = calls.withLock { $0.append(wire); return $0.count }
                #expect(!wire.contains("STALE-OUTPUT"))
                let answer: String
                if step == 1 {
                    #expect(wire.contains(goal) && !wire.contains(first) && !wire.contains(last))
                    if mixed {
                        await emit("STALE-OUTPUT")
                        try await f.sendFollowUp(to:parent, mode:.steer, correction, by:f.owner)
                    }
                    let one = try await f.sendFollowUp(to:parent, mode:mode, first)
                    let two = try await f.sendFollowUp(to:parent, mode:mode, last, by:f.owner)
                    #expect(one.sequence == (mixed ? 2 : 1) && two.sequence == one.sequence + 1)
                    #expect(try await store.claimQueuedReply() == nil)
                    answer = scenario == "queue" ? mainAnswer : "STALE-OUTPUT"
                } else if mixed && step == 2 {
                    #expect(wire.contains(goal) && wire.contains(correction))
                    #expect(!wire.contains(first) && !wire.contains(last))
                    await emit(mainAnswer)
                    answer = mainAnswer
                } else if mode == .steer {
                    #expect(request.context.currentMessage.text == goal)
                    let firstRange = try #require(wire.range(of:first))
                    let lastRange = try #require(wire.range(of:last))
                    #expect(firstRange.upperBound <= lastRange.lowerBound)
                    #expect(!wire.contains("STALE-OUTPUT"))
                    answer = mainAnswer
                } else if step == (mixed ? 3 : 2) {
                    #expect(request.context.currentMessage.text == first)
                    #expect(wire.contains(mainAnswer) && !wire.contains(last))
                    if mixed {
                        let history = try request.context.renderedHistory()
                        let users = history.filter { $0.role == .user }.map(\.text).joined(separator:"\n")
                        let original = try #require(users.range(of:goal))
                        let revised = try #require(users.range(of:correction))
                        #expect(original.upperBound <= revised.lowerBound)
                        #expect(!request.context.applicationInstructions.contains("ZR91"))
                        #expect(!history.contains { $0.role == .assistant && $0.text.contains("ZR91") })
                        let update = try #require(wire.range(of:correction))
                        let reply = try #require(wire.range(of:mainAnswer))
                        #expect(update.upperBound <= reply.lowerBound)
                    }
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
        let statuses: [ChatFollowUpStatus] = mixed ? [.applied,.queued,.queued]
            : (mode == .queue ? [.queued,.queued] : [.applied,.applied])
        #expect(receipts.map(\.status) == statuses)
        #expect(after.context.traces[parent.run.id]?.calls == (scenario == "queue" ? 1 : 2))
        if mode == .queue {
            for receipt in receipts where receipt.mode == .queue {
                let child = try #require(try await store.claimQueuedReply())
                try #require(child.run.id == receipt.queuedTaskID)
                try #require(await run(child) == .completed)
            }
        }
        #expect(try await store.claimQueuedReply() == nil)
        let final = await store.snapshot()
        #expect(final.runs.count == (mode == .queue ? 3 : 1))
        #expect(final.runs.allSatisfy { $0.status == .completed })
        #expect(calls.withLock { $0.count } == (mixed ? 4 : mode == .queue ? 3 : 2))
    }
}
