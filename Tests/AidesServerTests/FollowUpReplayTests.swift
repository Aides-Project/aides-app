import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// The synthetic transport sees only complete user amendments and the one
/// delivered assistant reply, including after a restart or a queued successor.
struct FollowUpReplayTests {
    @Test(arguments: ["插问：一打是多少？继续用中文。", "进度怎样？请保留原编号。"])
    func recoveryBeforeTheFirstDispatchDoesNotCreateASideCall(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        _ = try await ReviewTestLibrary(root:f.root,store:service.store)
        let model = try #require(await service.store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let goal = "写一首短诗，末尾保留代号 BK57。"
        let input = NewMessage(text:goal,modelID:model.id,approveCloud:false,cloudPreferenceRevision:nil,
            computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil,requestID:UUID())
        _ = try await service.message(in:f.chat.id,input:input,deviceID:f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let side = try await f.sendFollowUp(to: claim, mode: .steer, text)
        #expect(side.answer == nil && side.status == .received)
        #expect(await service.store.snapshot().context.calls.isEmpty)
        let live = try await AidesService(host:service.host)
        let waiting = await live.store.snapshot().chatState(for:f.peer)
        #expect(waiting.tasks.first { $0.id == claim.run.id }?.status == .waiting)
        let restored = try #require(waiting.chatFollowUps.first { $0.id == side.id })
        #expect(restored.answer == nil && restored.continued != true && restored.text == text)
        let models = try await ReviewTestLibrary(root:f.root,store:live.store)
        _ = try await live.resumeTask(claim.run.id,deviceID:f.owner)
        let resumed = try #require(try await live.store.claimQueuedReply())
        #expect(resumed.run.id == claim.run.id && resumed.owner.attemptID != claim.owner.attemptID)
        let claimed = await live.store.snapshot().chatState(for:f.owner)
        #expect(claimed.chatFollowUps.first { $0.id == side.id }?.continued != true)

        let parent = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request,_,_ in
                #expect(request.context.currentMessage.text == goal)
                #expect(request.context.userUpdates == [text])
                let current = await live.store.snapshot().chatState(for:f.peer)
                #expect(current.chatFollowUps.first { $0.id == side.id }?.continued == true)
                return ModelOutput(text:"风吹过山岗。BK57",inputTokens:9,outputTokens:4)
            })
        let next = ModelGateway(host:live.host,store:live.store,chatGPT:live.chatGPT,
                                localModels:models.library,client:parent)
        let result = await AgentRuntime(resumed,gateway:next,notifications:ReplyNotifications(),
            registry:.init(workspace:live.host.directory),useLoop:true).run()
        #expect(result == .completed)
        let completed = await live.store.snapshot()
        let calls = completed.context.calls.values.filter { $0.taskID == claim.run.id && $0.purpose == .reply }
        #expect(calls.count == 1 && calls.allSatisfy { $0.receivedAt != nil })
        let done = try #require(completed.context.requests[claim.run.id]?.followUps?.first)
        #expect(done.display.continued == true && done.display.answer == nil)
        #expect(done.steeringText == text && !done.legacyDelivery)
    }

    @Test(arguments:["apples","tail","implicit","plain","combined","reminder","retain","language","brief",
                     "fieldName","fieldRequired","fieldChange","fieldPosition","fieldDifferent","fieldOther"], [false,true])
    func aSavedAmendmentStaysWithItsOriginalAndDeliveredReply(_ sample: String, _ restart: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let field = sample.hasPrefix("field")
        let original = sample == "fieldOther" ? "列出交接步骤。首行保留交接暗号 ST36，必须包含暗号。" :
            field ? "请为竹厅工作坊列出六个准备步骤，每步一句话。最后一行写上本次入场编号 KD82，必须包含编号。" :
            "请给展览写三条入场清单，末行保留编号 MU58。" +
            (sample == "reminder" ? "每步一句话。" : sample == "retain" ? "Use one sentence per step." : "")
        let question: String
        let supplement: String
        switch sample {
        case "apples":
            question = "10 个苹果吃掉 3 个还剩几个？"
            supplement = "插问：" + question
        case "tail", "combined":
            question = "12 加 17 等于多少？"
            supplement = "插问一个小问题：" + question + "请先答这一点，再继续原来的清单，不要省略最后的编号。" +
                (sample == "combined" ? "另加标签 WY14。" : "")
        case "reminder":
            question = "先回答光年是距离单位吗？"
            supplement = question + "再继续原清单，每步一句话。"
        case "fieldName","fieldChange","fieldPosition","fieldDifferent":
            question = "先回答 3 加 8 是多少？"
            supplement = question + "再继续原清单，记得" +
                (sample == "fieldPosition" ? "首行" : "末行") +
                (sample == "fieldDifferent" ? "的离场编号。" : "的入场编号。") +
                (sample == "fieldChange" ? "改为英文，每行两个词。" : "")
        case "fieldRequired":
            question = "12 加 17 等于多少？"
            supplement = "插问一个小问题：" + question + "请先答这一点，再继续原来的清单，不要省略最后的编号。"
        case "fieldOther":
            question = "顺风的反义词是什么？"
            supplement = question + "继续任务，记得第一行的交接暗号。"
        case "retain":
            question = "What is a haiku?"
            supplement = "Side question: " + question + " Then resume the checklist. Use one sentence per step."
        case "language":
            question = "一打是多少？"
            supplement = "插问：" + question + "继续用中文。"
        case "brief":
            question = "How many?"
            supplement = "Side question: " + question + " Then continue briefly."
        case "implicit":
            question = "12 加 17 等于多少？"
            supplement = question + "继续做你之前的清单。"
        default:
            question = "How many wheels does a bicycle have?"
            supplement = "Side question: " + question
        }
        let afterDispatch = !["tail", "implicit", "language", "brief"].contains(sample)
        let next = sample == "apples" ? "刚才插问的答案是什么？只答数字，没有依据答 NONE。" : "复述刚才插问的答复，然后给出清单里的编号。"
        let marker = sample == "apples" ? String(Int.random(in:10000000...99999999)) : "Side answer " + String(UUID().uuidString.prefix(8))
        let answer = sample == "fieldOther" ? "交接暗号 ST36。整理文件，确认交付。" :
            field ? "1. 取票。2. 排队。3. 签到。4. 领取资料。5. 确认分组。6. 检查座位。入场编号 KD82。" :
            "1. 取票。2. 排队。3. 出示编号 MU58。" + (sample == "combined" ? "WY14" : "")
        let delivery = marker + "\n\n" + answer
        let lateRevision = "插问一个小问题：18 加 5 是多少？请先答这一点，再继续原来的清单，不要省略最后的编号。"
        let updates = afterDispatch ? [supplement, lateRevision] : [supplement]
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
                let output: String
                if input.blocks.contains(where:{ $0.kind == .progress && $0.label.hasPrefix("Lookup ") && $0.label.hasSuffix(" · catalog") }) {
                    #expect(!body.contains(marker))
                    output = #"{"action":"answer"}"#
                } else if input.currentMessage.text == next {
                    steps.withLock { $0.append("successor") }
                    let history = try input.renderedHistory()
                    let user = try #require(history.first { $0.sourceMessageID == parent.origin })
                    let assistant = try #require(history.first { $0.sourceMessageID == parent.run.id })
                    #expect(user.role == .user && assistant.role == .assistant)
                    #expect(user.localOnly == nil && assistant.localOnly == nil)
                    #expect(user.text.contains(original))
                    #expect(!user.text.contains(marker) && !input.applicationInstructions.contains(marker))
                    let expected = try ModelContext.priorUserText(original, updates: updates)
                    #expect(user.text == expected && assistant.text == delivery)
                    #expect(body.components(separatedBy: marker).count == 2)
                    output = "Successor complete."
                } else {
                    try #require(input.currentMessage.text == original)
                    let count = steps.withLock { $0.append("main"); return $0.count }
                    #expect(!body.contains(next) && !body.contains(marker))
                    if afterDispatch && count == 1 {
                        #expect(input.userUpdates.isEmpty && !body.contains(question))
                        await emit("1. 取票。")
                        try await addQuestion()
                        output = "Superseded main reply"
                    } else if afterDispatch && count == 2 {
                        #expect(input.userUpdates == [supplement] && !body.contains(lateRevision))
                        try await f.sendFollowUp(to:parent,mode:.steer,lateRevision,by:f.owner)
                        output = "Superseded main reply"
                    } else {
                        #expect(input.userUpdates == updates && body.contains(supplement))
                        #expect(!body.contains("Superseded main reply"))
                        output = delivery
                    }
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
        let order = afterDispatch ? ["main", "main", "main"] : ["main"]
        #expect(steps.withLock { $0 } == order)
        let live = restart ? try await AidesService(host:f.service.host) : f.service
        let models = restart ? try await ReviewTestLibrary(root:f.root,store:live.store).library : library.library
        let state = await live.store.snapshot()
        let accepted = state.chatState(for:f.owner).chatFollowUps
        let receipt = try #require(accepted.first)
        #expect(receipt.answer == nil && receipt.continued == true && receipt.status == .applied)
        let pin = try #require(state.context.requests[parent.run.id])
        let item = try #require(pin.followUps?.first)
        #expect(!item.legacyDelivery && item.steeringText == supplement)
        #expect(pin.steering.entries.map(\.text) == updates)
        #expect(pin.steering.blocks(.createReport))
        let calls = state.context.calls.filter { $0.value.taskID == parent.run.id && $0.value.purpose == .reply }
        #expect(calls.count == order.count && calls.values.allSatisfy { $0.receivedAt != nil })
        let delivered = try #require(pin.steeredReplyID)
        #expect(calls[delivered]?.receivedAt != nil)
        #expect(accepted.filter { $0.mode == .steer }.map(\.text) == updates)
        #expect(accepted.filter { $0.mode == .queue }.map(\.text) == (restart ? [] : [next]))
        #expect(state.app.chats.first?.messages.first { $0.id == parent.run.id }?.text == delivery)
        if restart { try await submit(live,text:next) }
        let successor = try #require(try await live.store.claimQueuedReply())
        if !restart { #expect(successor.run.id == accepted.first { $0.mode == .queue }?.queuedTaskID) }
        do {
            let ready = await live.store.snapshot()
            let chat = try #require(ready.app.chats.first { $0.id == f.chat.id })
            let before = try #require(chat.messages.firstIndex { $0.id == successor.origin })
            let history = ChatHistory(ready, chat: chat, before: before, work: successor.run, local: true)
            let complete = try ModelContext.priorUserText(original, updates: updates)
            let remaining = try ModelContext.priorUserText(original, updates: Array(updates.dropFirst()))
            #expect(history.planningTurns.map { $0.map(\.text) } == [[complete, delivery]])
            #expect(history.search(marker).isEmpty) // Already in the recent window.
            #expect(!MemoryWorkspaceAdapter.canReference(parent.run.id, in: ready))
            let cloud = ChatHistory(ready, chat: chat, before: before, work: successor.run, local: false)
            #expect(cloud.recent.map(\.text) == [complete, delivery])

            var forgotten = ready
            forgotten.context.forgotten[receipt.id] = true
            let originalText = try ChatContextPreparation.prepare(work: successor.run, model: model, snapshot: forgotten)
            #expect(originalText.history.map(\.text) == [complete, delivery])
            var withdrawn = ready
            let slot = try #require(withdrawn.app.chats.firstIndex { $0.id == f.chat.id })
            withdrawn.app.chats[slot].messages.removeAll { $0.id == parent.origin || $0.id == parent.run.id }
            let rebuilt = try ChatContextPreparation.prepare(work: successor.run, model: model, snapshot: withdrawn)
            #expect(rebuilt.history.isEmpty)
            // A damaged or unrelated amendment cannot change the original
            // question, another valid update or the delivered answer.
            var tampered = ready
            tampered.context.requests[parent.run.id]?.followUps?[0].display.answer = marker
            let altered = try ChatContextPreparation.prepare(work:successor.run,model:model,snapshot:tampered)
            #expect(altered.history.map(\.text) == [remaining, delivery])
            var missing = ready
            missing.context.requests[parent.run.id]?.followUps?[0].independentQuestion = true
            let incomplete = try ChatContextPreparation.prepare(work:successor.run,model:model,snapshot:missing)
            #expect(incomplete.history.map(\.text) == [remaining, delivery])
            var replaced = ready
            var edited = ChatFollowUp(id:receipt.id,chatID:receipt.chatID,taskID:receipt.taskID,
                originMessageID:receipt.originMessageID,attemptID:receipt.attemptID,mode:.steer,
                text:receipt.text + " Use a different format.",sequence:receipt.sequence,
                status:receipt.status,queuedTaskID:nil)
            edited.progress = receipt.progress
            edited.continued = receipt.continued
            replaced.context.requests[parent.run.id]?.followUps?[0].display = edited
            let changed = try ChatContextPreparation.prepare(work:successor.run,model:model,snapshot:replaced)
            #expect(changed.history.map(\.text) == [remaining, delivery])
        }
        #expect(await run(live,models,successor) == .completed)
        #expect(steps.withLock { $0 } == order + ["successor"])
        let final = await live.store.snapshot()
        #expect(final.runs.count == 2 && final.runs.allSatisfy { $0.status == .completed })
    }
}
