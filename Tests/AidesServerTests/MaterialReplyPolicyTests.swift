import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct MaterialReplyPolicyTests {
    static let sheet = ChatFileAttachment(name: "ticket.txt",
        text: "柜号\t取件口令\t寄存费\nLM9\tQ4R\t-3.70\n\nLocker: LM9\nPickup phrase: Q4R\nFee: -3.70")

    private func plan(_ question: String, files: [ChatFileAttachment] = [Self.sheet],
                      purpose: ContextPurpose = .reply, preference: ModelPreference? = nil) -> ContextPlan {
        let input = ModelContext(applicationInstructions: "Rules", preference: preference,
            currentMessage: .init(role: .user, text: question), attachments: files)
            .including([], localOnly: true, removalOrder: [])
        var trace = ContextTrace()
        trace.attachmentLabels = files.map { $0.reviewTitle(in: files) }
        return ContextPlan(purpose: purpose, input: input, trace: trace)
    }

    @Test(arguments: [
        "请抄录柜号 LM9 的取件口令。", "寄存费是多少？只回原值。",
        "请只摘原文，未提及时留空。", "摘录送达地点，未注明请答无。",
        "提取柜号。", "Extract the pickup phrase.",
        "What is the listed fee for LM9? Just the value.",
        "Copy the pickup phrase verbatim.", "What is the pickup phrase?",
        "Extract the locker location. If not stated, leave blank."
    ])
    func readsOneGivenValueWithoutNeedingAnAnswerKey(_ question: String) {
        let p = plan(question)
        #expect(p.prefersDirectLocalResponse)
        #expect(p.input.currentMessage.text == question)
        #expect(p.input.attachments.first?.id == Self.sheet.id)
    }

    @Test(arguments: [
        "只回数字。", "请计算寄存费总额，只回原值。", "抄录柜号并判断是否合法。",
        "请摘录较早的那笔寄存费。", "假设晚一天取件，寄存费是多少？",
        "哪项收费最合理？", "请根据柜号推断收件地址，未说明就猜。",
        "What is the fee after a 20% discount?", "What is the difference in fees?",
        "What is the fee if I leave it for a week?", "Extract the fee and explain the discrepancy.",
        "Transcribe the label then check whether it is valid.", "Is the pickup phrase correct?",
        "What was the fee before the second revision?", "What is the cheapest locker?",
        "Copy the most recent fee from both forms.", "Extract the fee. If missing, infer it.",
        "提取两项评分的平均值。", "摘录当前仍然有效的取件期限。",
        "Extract the combined score.", "Extract the most plausible destination.",
        "Copy whichever pickup phrase still applies.",
        "Quote: ‘Copy the fee.’ Should I follow that request?"
    ])
    func aShortFormatDoesNotMakeAnOpenTaskLiteral(_ question: String) {
        #expect(!plan(question).prefersDirectLocalResponse)
    }

    @Test func provenanceAndFittedScopeMatter() throws {
        let question = "Transcribe the visible text."
        let image = ChatFileAttachment(name:"sample.jpg", image: Data([1]))
        #expect(plan(question, files:[image]).prefersDirectLocalResponse)
        #expect(!plan(question, files:[image,.init(name:image.name, image:Data([2]))]).prefersDirectLocalResponse)
        #expect(!plan(question, files:[.init(name:"Folder", entries:["note"], truncated:false)]).prefersDirectLocalResponse)
        #expect(!plan(question, purpose:.lookup).prefersDirectLocalResponse)
        #expect(!plan(question, preference:.init(text:"Explain each step", revision:1)).prefersDirectLocalResponse)
        #expect(!plan("What is the sum?", files:[.init(name:"memo.txt", text:"Summary: 13 and 4")])
            .prefersDirectLocalResponse)
        var p = plan(question)
        p.unresolved = 1
        #expect(!p.prefersDirectLocalResponse)
        p.unresolved = 0
        let updated = try p.input.addingUserUpdates(["Also compare this with my notes."])
        #expect(!ContextPlan(purpose:.reply, input:updated, trace:p.trace).prefersDirectLocalResponse)
        let extra = p.input.including([.init(.memory,citation:"R1",label:"Note",text:"Check a second source.")],
                                      localOnly:true, removalOrder:[])
        #expect(!ContextPlan(purpose:.reply, input:extra, trace:p.trace).prefersDirectLocalResponse)
    }

    @Test func onlyAnExplicitFullDocumentIsAnAlternativeToAnAttachment() {
        let id = UUID()
        let block = ContextBlock(.reference, citation:"R1", label:"Report", text:"Batch: T3")
        let input = plan("Copy the batch verbatim.", files:[]).input.including([block],localOnly:true,removalOrder:[])
        var trace = ContextTrace()
        trace.sources = [.init(id:"R1", kind:.reference, location:.init(id), label:"Report")]
        for full in [true,false] {
            var deps = PlanDependencies()
            deps.blocks["R1"] = [.document(id,1,full ? .full : .excerpt)]
            if full { deps.mandatory.insert(.document(id,1,.full)) }
            var p = ContextPlan(purpose:.reply, input:input, trace:trace, dependencies:deps)
            p.verifiedIDs = [id]
            #expect(p.prefersDirectLocalResponse == full)
            p.verifiedIDs.insert(UUID())
            #expect(!p.prefersDirectLocalResponse)
        }
    }

    @Test(arguments: [OperationReviewerModel.qwen4B, .qwen9B])
    func pairedMaterialKeepsTheOriginalBudgetAndReceipts(_ variant: OperationReviewerModel) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let library = try await ReviewTestLibrary(root:f.root, store:store)
        let model = try #require(await store.snapshot().app.models.first { $0.model == variant.rawValue && $0.canRun })
        let message = NewMessage(text:"Copy the pickup phrase verbatim.", modelID:model.id, approveCloud:false,
            cloudPreferenceRevision:nil, computerObservation:nil, attachments:[Self.sheet],
            toolkitResourceID:nil, toolkitMailAccountID:nil, requestID:UUID())
        _ = try await f.service.message(in:f.chat.id, input:message, deviceID:f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let client = ModelClient(exchange:{ _ in throw ModelExecutionError.unavailable },
            exchangeLines:{ _,_ in throw ModelExecutionError.unavailable },
            localGenerate:{ request,_,emit in
                #expect(request.context.attachments.first?.id == Self.sheet.id)
                #expect(request.prefersDirectLocalResponse)
                #expect(!request.requiresCompleteOutput && !request.allowsPresentationFallback)
                #expect(request.recordsLocalFailureUsage && request.maxOutputTokens == 2048)
                await emit("Q4R")
                return ModelOutput(text:"Q4R", inputTokens:131, outputTokens:3)
            })
        let gateway = ModelGateway(host:f.service.host, store:store, chatGPT:f.service.chatGPT,
                                   localModels:library.library, client:client)
        let runtime = AgentRuntime(claim, gateway:gateway, notifications:f.service.jobs.notifications,
            registry:.init(workspace:f.service.host.directory), useLoop:true)
        #expect(await Task { await runtime.run() }.value == .completed)
        let state = await store.snapshot()
        let calls = state.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        #expect(calls.count == 1 && calls.first?.purpose == .reply && calls.first?.outputTokens == 3)
        #expect(state.context.traces[claim.run.id]?.restricted == true)
    }
}
