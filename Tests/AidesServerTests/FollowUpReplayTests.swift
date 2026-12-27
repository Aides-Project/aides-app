import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// The transport produces a unique side answer that occurs in neither the
/// user's question nor the main delivery. Inspect what the next request was
/// actually sent, not just the follow-up row in the synchronized transcript.
struct FollowUpReplayTests {
    @Test(arguments:["apples","tail","implicit","plain"],[false,true])
    func independentAnswerReachesOnlyTheLocalSuccessor(_ sample: String, _ restart: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let original = "请给展览写三条入场清单，末行保留编号 MU58。"
        let question: String
        let supplement: String
        switch sample {
        case "apples":
            question = "10 个苹果吃掉 3 个还剩几个？"
            supplement = "插问：" + question
        case "tail":
            question = "12 加 17 等于多少？"
            supplement = "插问一个小问题：" + question + "请先答这一点，再继续原来的清单，不要省略最后的编号。"
        case "implicit":
            question = "12 加 17 等于多少？"
            supplement = question + "继续做你之前的清单。"
        default:
            question = "How many wheels does a bicycle have?"
            supplement = "Side question: " + question
        }
        let afterDispatch = sample == "apples" || sample == "plain"
        let next = "复述刚才插问的答复，然后给出清单里的编号。"
        let marker = "Side answer " + String(UUID().uuidString.prefix(8))
        let answer = "1. 取票。2. 排队。3. 出示编号 MU58。"
        let refused = "插问：海水为什么是咸的？"
        let lateRevision = "插问一个小问题：18 加 5 是多少？请先答这一点，再继续原来的清单，不要省略最后的编号。"
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root,store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        @Sendable func submit(_ service: AidesService, text: String) async throws {
            let message = NewMessage(text:text,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
                computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,requestID:UUID())
            _ = try await service.message(in:f.chat.id,input:message,deviceID:f.owner)
        }
        try await submit(f.service,text:original)
        let parent = try #require(try await store.claimQueuedReply())
        @Sendable func addQuestion() async throws {
            let received = try await f.sendFollowUp(to:parent,mode:.steer,supplement)
            #expect(received.answer == nil && received.status == .received)
            try await f.expectFinalSlotConflict(parent,refused)
            if !restart { try await f.sendFollowUp(to:parent,mode:.queue,next,by:f.owner) }
            #expect(try await store.claimQueuedReply() == nil)
        }
        if !afterDispatch { try await addQuestion() }

        let steps = Mutex<[String]>([])
        let transport = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request,_,emit in
                let input = request.context
                let body = try input.reviewableText()
                #expect(!body.contains(refused) && !body.contains(lateRevision))
                let output: String
                if input.blocks.contains(where:{ $0.label.hasPrefix("Lookup ") }) {
                    #expect(!body.contains(marker))
                    output = #"{"action":"answer"}"#
                } else if input.currentMessage.text == next {
                    steps.withLock { $0.append("successor") }
                    let history = try input.renderedHistory()
                    let user = try #require(history.first { $0.sourceMessageID == parent.origin })
                    let assistant = try #require(history.first { $0.sourceMessageID == parent.run.id })
                    #expect(user.role == .user && assistant.role == .assistant)
                    #expect(user.localOnly == true && assistant.localOnly == true)
                    #expect(user.text.contains(original) && user.text.contains(question))
                    #expect(!user.text.contains(marker) && !input.applicationInstructions.contains(marker))
                    let first = try #require(assistant.text.range(of:marker))
                    let last = try #require(assistant.text.range(of:answer))
                    #expect(first.upperBound <= last.lowerBound)
                    #expect(body.components(separatedBy:marker).count == 2)
                    output = "Successor complete."
                } else if input.currentMessage.text == original {
                    let count = steps.withLock { $0.append("main"); return $0.count }
                    if afterDispatch && count == 1 {
                        await emit("1. 取票。")
                        if sample == "plain" {
                            // A new main constraint plus an independent answer
                            // cannot both fit into the last remaining reply.
                            try await f.expectFinalSlotConflict(parent,lateRevision)
                        }
                        try await addQuestion()
                    }
                    if sample == "tail" {
                        #expect(input.userUpdates.contains { $0.contains("不要省略最后的编号") })
                    }
                    #expect(!body.contains(next) && !body.contains(marker))
                    output = answer
                } else {
                    steps.withLock { $0.append("side") }
                    #expect(input.currentMessage.text == question)
                    #expect(input.currentMessage.role == .user && input.localOnly)
                    #expect(input.history.isEmpty && input.attachments.isEmpty && input.blocks.isEmpty)
                    #expect(!body.contains("MU58") && !body.contains("不要省略最后的编号"))
                    output = marker
                }
                return ModelOutput(text:output,inputTokens:nil,outputTokens:nil)
            })
        func run(_ service: AidesService, _ models: LocalModelLibrary, _ claim: ClaimedReply) async -> WorkStatus {
            let gateway = ModelGateway(host:service.host,store:service.store,chatGPT:service.chatGPT,
                                       localModels:models,client:transport)
            return await AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),
                registry:.init(workspace:service.host.directory),useLoop:true).run()
        }
        try #require(await run(f.service,library.library,parent) == .completed)
        let order = afterDispatch ? ["main","side"] : ["side","main"]
        #expect(steps.withLock { $0 } == order)
        let live = restart ? try await AidesService(host:f.service.host) : f.service
        let models = restart ? try await ReviewTestLibrary(root:f.root,store:live.store).library : library.library
        let state = await live.store.snapshot()
        let accepted = state.chatState(for:f.owner).chatFollowUps
        let receipt = try #require(accepted.first)
        #expect(receipt.answer == marker && receipt.continued == true && receipt.status == .applied)
        #expect(accepted.map(\.text) == (restart ? [supplement] : [supplement,next]))
        #expect(state.app.chats.first?.messages.first { $0.id == parent.run.id }?.text == answer)
        if restart { try await submit(live,text:next) }
        let successor = try #require(try await live.store.claimQueuedReply())
        if !restart { #expect(successor.run.id == accepted.last?.queuedTaskID) }
        #expect(await run(live,models,successor) == .completed)
        #expect(steps.withLock { $0 } == order + ["successor"])
        let final = await live.store.snapshot()
        #expect(final.runs.count == 2 && final.runs.allSatisfy { $0.status == .completed })
    }
}
