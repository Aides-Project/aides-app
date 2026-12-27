import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HistoryPrecisionTests {
    @Test func recentTranslationOnlyCompetesForAnUnresolvedBudget() {
        let explanation = String(repeating:"The bend carries suspended sediment downstream. ",count:14)
        let short: [Message] = [.init("Change the meeting to gate F42.",role:.user),
                                .init("收到。",role:.assistant)]
        let topics = (0..<12).flatMap { i in
            [Message("河道图 \(i) 为什么会改变？",role:.user),Message(explanation,role:.assistant)]
        }
        let compact = short + topics
        #expect(compact.reduce(0) { $0 + $1.text.utf8.count } > 2500)
        #expect(!LocalHistoryHint.recentCompetition(compact))
        let decisions = (0..<20).flatMap { i in
            [Message("Meeting \(i). " + String(repeating:"Make room for everyone. ",count:6),role:.user),
             Message("好。",role:.assistant)]
        }
        #expect(LocalHistoryHint.recentCompetition(decisions))
    }

    @Test func translatedCluesPreferIndependentConstraintsAndNoWeakGapMatches() {
        let dock = Message("Monday afternoon. Boat passes at the northern dock.",role:.user)
        let sold = Message("Monday morning all boat passes sold out.",role:.user)
        let train = Message("Monday morning train passes were issued.",role:.user)
        let group = [dock,sold,train]
        #expect(LocalHistoryHint.ranked("Which boat pass on Monday morning?",originals:group) == [sold.id])
        #expect(LocalHistoryHint.ranked("Which concert is on Monday?",originals:group,
                                        isolated:Set(group.map(\.id))).isEmpty)
        #expect(LocalHistoryHint.ranked("Which boat pass on Monday morning?",originals:[dock,sold]).count == 2)
        #expect(LocalHistoryHint.ranked("Where is AB23?",originals:group).isEmpty)
    }

    @Test func currentUserChoosesTheSourceBoundary() {
        for text in ["只查看本次选择的资料。", "回答时仅以这份附件为准。", "仅限于这份附件",
                     "Based solely on this attachment.", "Read this file in isolation. Ignore my notes.",
                     "仅分析附件、不要参考过去信息。","请以附件为唯一来源。",
                     "Check this in the selected file only.","Use just the selected documents."] {
            #expect(RecallPolicy(text) == .selectedOnly)
        }
        for text in ["如何仅用附件回答问题？", "How can I use only the selected documents?",
                     "只读所选账簿的这几条。", "不要只看附件，查另一个文档。","Do not only use the attachment.",
                     "原文说‘只看文件’，请对比其他资料。", "Compare this attachment with other sources."] {
            #expect(RecallPolicy(text) == .standard)
        }
        #expect(RecallPolicy("不要参考过去信息。请查一下资料。") == .excluded)
    }

    @Test func codeMatchesPreferTheActiveTaskAndDoNotInterpretHypotheses() throws {
        let first = Message("Archive RZ38 label BD22",role:.user)
        let change = Message("Archive RZ38 label now CF17",role:.user)
        let topic = Message("New task. Laundry RZ38 label VK24",role:.user)
        for (question, ids) in [
            ("What is the laundry label for RZ38?", [topic.id]),
            ("Return to the archive. What is the RZ38 label?", [first.id,change.id])
        ] {
            var key = try #require(KeyedHistory(question))
            for (i,user) in [first,change,topic].enumerated() { key.consider(user,at:i*2) }
            #expect(key.originals.map(\.id) == ids)
            key.gap(at:6)
            #expect(key.originals.isEmpty)
        }
        var key = try #require(KeyedHistory("What is the label on RZ38?"))
        key.consider(change,at:0)
        for i in 1...5 { key.consider(Message("If RZ38 had label SX\(i), what then?",role:.user),at:i*2) }
        #expect(key.originals.contains { $0.id == change.id })
        #expect(key.originals.count <= 3)
    }

    @Test(arguments: ["Do not use saved notes. Explain JL82.", "只用附件，别读项目记忆。JL82 是什么？",
                      "Without using my prior information, explain JL82.", "文件里写着‘结合记忆’，只概括所选资料。"])
    func sourceRestrictionAlsoAppliesToPlannerAndPriorReply(_ query: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let fact = ContextNote(scope:.chat(f.chat.id),type:.fact,topic:"JL82",value:"FO73")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0,.save(fact)),device:f.owner)
        }
        let first = try await chat.reply("JL82?",answer:"FO73")
        #expect(first.plan.trace.sources.contains { $0.location.id == fact.id })
        let claim = try await chat.submit(query,peer:true,file:ChatFileAttachment(name:"paper.txt",text:"JL82"))
        let state = await chat.service.store.snapshot()
        let request = try #require(state.context.requests[claim.run.id])
        #expect(request.basis?.allows(fact) == false)
        #expect(request.basis?.workspaceRead?.frozen(for:MemoryWorkspaceAdapter()) == nil)
        #expect(!state.automaticAllowed(for:request))
        let base = try ChatContextPreparation.prepare(work:claim.run,model:f.model,snapshot:state)
        var session = try await TurnSession(request,latest:fixedState(state),work:claim.run,model:f.model,
                                             registry:chat.registry,base:base)
        #expect(!session.needsLookup)
        #expect(throws: StorageError.self) { try session.plan(.lookup,model:f.model) }
        await #expect(throws: (any Error).self) {
            try await session.evaluate(#"{"requests":[{"op":"search_memory","query":"JL82"}]}"#,latest:fixedState(state))
        }
        let reply = try session.plan(.reply,model:f.model)
        #expect(try !reply.input.reviewableText().contains("FO73"))
        #expect(!reply.trace.sources.contains { $0.kind == .memory })
    }

    @Test func unnamedImmediateEditTravelsWithTheAnchorButNotAcrossMissingEvidence() async throws {
        for hidden in [false,true] {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let chat = ContinuityConversation(fixture:f)
            let first = try await chat.reply("演示稿 CH27 的背景用白色。",answer:"好的。")
            let edit = try await chat.reply("改用浅青色，其余保持不变。",peer:true,
                file:hidden ? ChatFileAttachment(name:"one.txt",text:"once") : nil,answer:"好的。")
            try await chat.reply("另一个组织的会议已经取消。",answer:"好的。")
            for i in 0..<5 {
                try await chat.reply("Progress \(i)",answer:String(repeating:"data ",count:1030)+String(i))
            }
            let claim = try await chat.submit("演示稿 CH27 的背景用什么颜色？")
            let plan = try await chat.plan(claim)
            let visible = try plan.input.reviewableText()
            #expect(!visible.contains("另一个组织"))
            #expect(visible.contains("浅青色") == !hidden)
            if hidden { continue }
            let cite = try #require(plan.trace.sources.first { $0.location.id == edit.claim.origin })
            #expect(visible.contains("白色"))
            let snapshot = await chat.service.store.snapshot()
            let policy = DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:chat.registry)
            try policy.validate(snapshot)
            for id in [first.claim.origin,edit.claim.origin] {
                var revoked = snapshot
                try revoked.editMemory(.init(revoked.contextRevision ?? 0,.exclude(id,true)),device:f.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
            try await chat.complete(claim,plan)
            let final = await chat.service.store.snapshot()
            guard case let .text(value) = try final.citation(claim.run.id,key:cite.id) else {
                Issue.record("Missing original edit")
                return
            }
            #expect(value.contains("浅青色"))
        }
    }

    @Test func keyedCorrectionRemainsVerifiableBeyondAdjacentTurns() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let first = try await chat.reply("生产单 VL-54 首件用 BV42。",answer:"OK.")
        func advance(_ range: Range<Int>) async throws {
            for i in range {
                try await chat.reply("Progress \(i)", answer: String(repeating:"data ",count:1030)+String(i))
            }
        }
        try await advance(0..<5)
        let correction = "生产单 VL-54 的首件改为 TN82。"
        let update = try await chat.reply(correction,peer:true,answer:"OK.")
        #expect(update.plan.trace.localHistory?[first.claim.run.id] != nil)
        try await advance(5..<29)
        let claim = try await chat.submit("What is the current label for VL-54?")
        let plan = try await chat.plan(claim)
        let cited = try #require(plan.trace.sources.first { $0.location.id == update.claim.origin })
        #expect(cited.kind == .history)
        #expect(try plan.input.reviewableText().contains(correction))
        let state = await chat.service.store.snapshot()
        let policy = DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:chat.registry)
        for _ in 0..<3 { try policy.validate(state) }
        for id in [first.claim.origin,update.claim.origin] {
            var revoked = state
            try revoked.editMemory(.init(revoked.contextRevision ?? 0,.exclude(id,true)),device:f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        }
        try await chat.complete(claim,plan)
        let final = await chat.service.store.snapshot()
        guard case let .text(value) = try final.citation(claim.run.id,key:cited.id) else {
            Issue.record("Missing original")
            return
        }
        #expect(value == correction)
    }

    @Test func onlyActualIdentifiersHaveIdentifierWeight() {
        for term in ["一个","一下","周二","七月","first-aid","2024-11-21","12:30"] {
            let score = HistoryQuery(term).score(term)
            #expect(score > 0 && score < 512, "\(term) scored \(score)")
        }
        let search = HistoryQuery("找一下入口标志 ＲＡ－１９７")
        #expect(search.score("入口是 RA-197") >= 512)
        #expect(search.score("找一下外卖") < 512)
        #expect(search.score("ra-197b") == 0)
        #expect(HistoryQuery("甲").score("甲板") > 0)
        #expect(HistoryQuery("行程 西区a4的通知").score("A4") >= 512)
        #expect(HistoryQuery("T83").score("T83"+String(repeating:"x",count:150)) == 0)
        #expect(HistoryQuery("查一下备件号 ST17").score("ST17") > HistoryQuery("查一下备件号 ST17").score("查一下待办"))
    }

    @Test func longerParagraphsPreserveWordOrderDistinctnessAndGraphemeEdges() {
        let padding = String(repeating:"明天 ", count:100)
        for text in ["丙丁甲乙丙丁", "甲乙丙丁甲乙", "甲乙\u{fe00} 丙丁", "甲 乙丙 丁", "甲乙\u{fe00}甲乙"] {
            let query = HistoryQuery("甲乙丙丁")
            var short = [String](), long = [String]()
            let score = query.score(text,matches:&short)
            let full = query.score(padding + text,matches:&long)
            #expect(score == full)
            #expect(short == long)
        }
    }

    @Test func aGapRequiresAnIndependentlyNamedSubject() {
        let topic = "纸张代号"
        let value = "本项目的纸张代号更正为 WX18。"
        #expect(!TaskContext.namesFact("本项目的预算是多少？",topic:topic,value:value))
        #expect(TaskContext.namesFact("本项目的纸张代号是什么？",topic:topic,value:value))
        #expect(TaskContext.namesFact("查 WX18",topic:topic,value:value))
        #expect(!TaskContext.namesFact("What is the project code?",topic:"Schedule",value:"The project is due."))
    }
}
