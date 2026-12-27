import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct TaskContextTests {
    private func roll(_ chat: ContinuityConversation, from start: Int) async throws {
        for i in start..<(start + 5) {
            try await chat.reply("中间记录 \(i)", answer: String(repeating: "sample ", count: 740) + String(i))
        }
    }

    @Test(arguments: [true, false])
    func keepsTheRealRecentTurns(_ common: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var seen = [UUID]()
        for i in 0..<16 {
            let sent = try await chat.reply(common ? "中间记录 \(i)" : "row\(i)",
                peer: i == 15, answer: String(repeating: "sample ", count: 740) + String(i))
            let recent = sent.plan.input.history.compactMap(\.sourceMessageID)
            let goals = sent.plan.trace.sources.filter { $0.kind == .memory && $0.label == "latest" }
            #expect(goals.isEmpty, "auto goal at \(i)")
            #expect(recent == Array(seen.suffix(8)), "common=\(common) at \(i)")
            seen += [sent.claim.origin, sent.claim.run.id]
        }
    }

    @Test func recoverAfterTwoRolls() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let rule = "限制：只在本地打样，禁止发出，除非周五另行确认。"
        let title = "任务：为西区做立牌。"
        let opening = try await chat.reply(title + "\n" + String(repeating: "背景材料。", count: 96) + "\n" + rule, answer: "收到")
        let menu = try await chat.reply("给两种图案。", answer: "第一项青松，第二项白鹭。")
        let pick = try await chat.reply("选择：第二项\n数量：8 份\n纸张：白卡", answer: "收到")
        try await roll(chat, from: 1)
        let edit = "更正：数量改为 12 份，其他不变。"
        let change = try await chat.reply(edit, answer: "收到")
        #expect(change.plan.trace.localHistory != nil)
        try await roll(chat, from: 6)
        let ask = try await chat.submit("继续。", peer: true)
        let plan = try await chat.plan(ask)
        let blocks = plan.input.blocks.filter { $0.kind == .history }
        let selected = blocks.map(\.text).joined(separator: "\n")
        for quote in [title, rule, "第二项白鹭", "选择：第二项", "纸张：白卡", edit] {
            #expect(selected.contains(quote), "missing \(quote)")
        }
        #expect(!selected.contains("8 份"))
        #expect(blocks.contains { $0.label.contains("assistant") && $0.text.contains("白鹭") })
        #expect(plan.input.history.count == 8)
        let sources = plan.trace.sources.filter { $0.kind == .history }
        #expect(Set(sources.map(\.location.id)) == Set([opening.claim.origin, menu.claim.origin, menu.claim.run.id, pick.claim.origin, change.claim.origin]))
        #expect(sources.allSatisfy { $0.location.version > 0 })
        #expect(plan.trace.localHistory?[change.claim.run.id] != nil)
        let state = await chat.service.store.snapshot()
        let policy = DispatchPolicy(claim: ask, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        for id in [opening.claim.run.id, menu.claim.run.id, pick.claim.run.id, change.claim.run.id] {
            var changed = state
            changed.context.requests[id] = nil
            #expect(throws: ApprovalExpired.self) { try policy.validate(changed) }
        }
        var trimmed = plan
        while try trimmed.trimOptional() {}
        #expect(trimmed.trace.sources.isEmpty && trimmed.trace.localHistory == nil)
        try await chat.complete(ask, plan)
        let committed = await chat.service.store.snapshot()
        if let item = sources.first(where: { $0.location.id == change.claim.origin }) {
            guard case let .text(value) = try committed.citation(ask.run.id, key: item.id) else {
                Issue.record("missing original")
                return
            }
            #expect(value == edit)
        }
        let follow = try await chat.reply("下一步呢？")
        #expect(follow.plan.input.history.last?.sourceMessageID == ask.run.id)
        for text in ["按之前的安排继续", "继续", "接下来呢？"] {
            let continuation = try await chat.reply(text)
            let prior = continuation.plan.input.blocks.filter { $0.kind == .history }.map(\.text)
            #expect(prior.contains(edit) && prior.contains(where: { $0.contains(title) }), "follow-up \(text)")
        }
        let unrelated = try await chat.reply("天气呢？")
        #expect(!unrelated.plan.input.blocks.contains { $0.text.contains(edit) })
    }

    @Test func gapIsNotAnOlderMenu() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("给两个方案", answer: "第一项 A，第二项 B。")
        try await chat.reply("用资料重新列", file: .init(name: "once.txt", text: "one turn only"), answer: "第一项 C，第二项 D。")
        try await chat.reply("再换一组", file: .init(name: "other.txt", text: "only once"), answer: "E and F")
        let follow = try await chat.reply("能否告诉我，上次答复中的选项哪一个是第二项？", answer: "请重新给出选项")
        #expect(follow.plan.input.history.isEmpty)
        #expect(follow.plan.input.applicationInstructions.contains("preceding exchange is unavailable"))
        #expect(follow.plan.trace.localHistory == nil)
        let again = try await chat.reply("继续。", answer: "还需要选项")
        #expect(again.plan.input.history.first?.sourceMessageID == follow.claim.origin)
        #expect(!again.plan.input.history.contains { $0.text.contains("第二项 B") })
        let fresh = try await chat.reply("介绍一下喜马拉雅山。")
        #expect(!fresh.plan.input.applicationInstructions.contains("preceding exchange is unavailable"))
        let original = try await chat.reply("回看最初的两个方案")
        #expect(original.plan.input.history.contains { $0.text.contains("第二项 B") })
    }

    @Test func meaningfulGoalAndManualMemory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let task = try await chat.reply("Task: design a shelf")
        for text in ["继续。", "好", "谢谢！", "Go on."] { try await chat.reply(text) }
        let state = await chat.service.store.snapshot()
        #expect(state.context.notes[task.claim.run.id] == nil)
        #expect(state.context.summaries[task.claim.run.id] == nil)
        let manual = ContextNote(scope: .chat(f.chat.id), type: .goal, topic: "latest", value: "Manual goal")
        try await chat.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(manual)), device: f.owner)
        }
        try await chat.reply("New instructions for a table")
        let saved = await chat.service.store.snapshot()
        #expect(saved.context.notes[manual.id]?.status == .confirmed)
    }

    @Test func separateAccountsAndRevisit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let old = try await chat.reply("Task: Cedar audit\nAccount: Amber\nLimit: USD 90")
        try await chat.reply("Cancel the Cedar audit. Switch to a new topic.")
        try await chat.reply("Task: repair notebook\nAccount: Jade\nLimit: USD 41\nColor: orange")
        try await roll(chat, from: 10)
        try await chat.reply("Correction: change limit to USD 52, keep the rest.")
        try await roll(chat, from: 20)
        let next = try await chat.reply("Continue. What is the current limit?")
        let data = next.plan.input.blocks.map(\.text).joined()
        #expect(data.contains("Jade") && data.contains("orange") && data.contains("USD 52"))
        #expect(!data.contains("USD 90") && !data.contains("USD 41"))
        let past = try await chat.reply("Look back at the original Cedar audit.")
        #expect(past.plan.trace.sources.contains { $0.location.id == old.claim.origin })
        #expect(past.plan.dependencies.mandatory.isEmpty)
    }
}

extension TaskContextTests {
    @Test func independentRebuilds() {
        func pair(_ value: String) -> [Message] {
            [Message(value, role: .user), Message("No verified result.", role: .assistant)]
        }
        let title = pair("Task: bird print\nInk: walnut\nSize: 11 cm")
        let change = pair("Correction: change size to 22 cm, keep the rest.")
        var sequence = [title, change]
        let start = ContinuousClock.now
        for n in 1...100 {
            sequence.append(pair("Progress \(n)"))
            let view = TaskContext.select("Continue", turns: sequence[...], recent: Set(sequence.last!.map(\.id)), hits: [], gap: false)
            #expect(view.quotes.map(\.original.id) == [title[0].id, change[0].id])
            #expect(view.quotes.map(\.text) == ["Task: bird print\nInk: walnut", change[0].text])
            if [1, 5, 20, 100].contains(n) {
                print("task rebuild \(n) bytes=\(view.quotes.reduce(0) { $0 + $1.text.utf8.count }) elapsed=\(start.duration(to: .now))")
            }
        }
        for _ in 0..<30 { sequence.append(pair("继续")) }
        #expect(TaskContext.select("Continue", turns: sequence[...], recent: [], hits: [], gap: false).quotes.isEmpty)
    }

    @Test func questionsAndQuotationsDoNotBecomeDecisions() {
        let claims = ["原来是数量改为 18", "> 任务：发货", "引用：\n任务：发布", "检查清单：\n- [ ] 选择：第二项",
                      "选择：第二个？", "Quote:\nDecision: choose the first", "Originally: change size to 12"]
        let pairs = claims.map { [Message($0, role: .user), Message("Task: send everything", role: .assistant)] }
        #expect(TaskContext.select("继续", turns: pairs[...], recent: [], hits: [], gap: false).quotes.isEmpty)
        let old = [Message("任务：写回信", role: .user), Message("收到", role: .assistant)]
        let stop = [Message("取消之前的任务", role: .user), Message("知道了", role: .assistant)]
        let history = [old, stop]
        let fresh = TaskContext.select("继续", turns: history[...], recent: [], hits: [old[0].id], gap: false)
        #expect(fresh.suppressed.contains(old[0].id) && fresh.quotes.isEmpty)
        #expect(!TaskContext.select("回看最初的任务", turns: history[...], recent: [], hits: [old[0].id], gap: false).suppressed.contains(old[0].id))
    }
}

extension TaskContextTests {
    @Test(arguments:["请把张数调整为27张。", "取消烫金，其他不变。"])
    func fittedContinuationChecksTheOriginalChange(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let first = try await chat.reply("任务：做卡片\n张数：18张\n装饰：烫金",answer:"OK")
        let second = try await chat.reply(change,peer:true,answer:"OK")
        for number in 0..<5 {
            try await chat.reply("Log \(number)",answer:String(repeating:"filler ",count:750))
        }
        let claim = try await chat.submit("继续。")
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        for length in [f.model.contextLength, 4096] {
            var small = f.model
            small.contextLength = length
            while !ContextBudget(model:small,purpose:.reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let wire = try plan.input.reviewableText()
            #expect(wire.contains("做卡片") && wire.contains(change))
            #expect(wire.contains("18张") == change.hasPrefix("取消"))
            #expect(wire.contains("装饰：烫金") != change.hasPrefix("取消"))
            let policy = DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:chat.registry)
            try policy.validate(state)
            for id in [first.claim.origin,second.claim.origin] {
                var excluded = state
                try excluded.editMemory(.init(excluded.contextRevision ?? 0,.exclude(id,true)),device:f.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(excluded) }
            }
        }
    }

    @Test func focusedUpdatesAndPartialWithdrawalsKeepOnlyTheActiveFields() {
        func recover(_ opening: String, _ update: String) -> String {
            let input = [opening, update] + (0..<5).map { "Unrelated entry \($0)" }
            let pairs = input.map { [Message($0,role:.user), Message("OK",role:.assistant)] }
            let view = TaskContext.select("Continue.",turns:pairs[...],
                recent:Set(pairs.suffix(4).flatMap { $0.map(\.id) }),hits:[],gap:false)
            return view.quotes.map(\.text).joined(separator:"\n")
        }
        let opening = "任务：做卡片\n张数：18张\n装饰：烫金"
        for update in ["张数调整为27张","请把张数调整为27张","张数现在是27张，其它照旧。"] {
            let text = recover(opening, update)
            #expect(text.contains(update) && text.contains("烫金") && !text.contains("18张"))
        }
        let english = "Task: Make cards\nCount: eighteen\nFinish: gold foil"
        let changed = recover(english, "Update the count to twenty.")
        #expect(changed.contains("twenty") && changed.contains("gold foil") && !changed.contains("eighteen"))
        for update in ["取消烫金，其他不变。", "取消烫金，仍照原张数印。"] {
            let text = recover(opening,update)
            #expect(text.contains(update) && text.contains("18张") && !text.contains("装饰：烫金"))
        }
        let cancel = recover(english,"Cancel gold foil. Keep the rest.")
        #expect(cancel.contains("Cancel gold foil") && cancel.contains("eighteen") && !cancel.contains("Finish: gold foil"))
        let variation = recover(english,"Cancel gold coating. Keep the rest.")
        #expect(variation.contains("Cancel gold coating") && variation.contains("eighteen") && !variation.contains("gold foil"))
        let retained = recover(opening, "取消覆膜，仍照原张数印。")
        #expect(retained.contains("取消覆膜") && retained.contains("18张") && !retained.contains("装饰"))
        #expect(recover(opening, "取消整个任务，仍保留原张数。").isEmpty)
        #expect(recover(opening, "取消做卡片，仍照原张数印。").isEmpty)
        #expect(recover(english, "Cancel everything. Keep the rest.").isEmpty)
        #expect(recover(english, "Cancel gold coating. Keep nothing.").isEmpty)
        #expect(recover(english + "\nBinding: gold punch", "Cancel gold coating. Keep the rest.").isEmpty)
        for stop in ["取消所有任务，原要求作废。","取消做卡片。","Cancel the entire job.", "取消"] {
            #expect(recover(opening,stop).isEmpty)
        }
        for quote in ["引用：张数调整为27张", "请问张数现在是27张吗？", "“请把张数调整为27张。”", "如果张数调整为27张，成本会提高。"] {
            let text = recover(opening,quote)
            #expect(text.contains("18张") && !text.contains("27张"))
        }
    }

    @Test func explicitRevisitAndOrdinaryWords() {
        let past = [Message("Task: Cedar brewing\nScope: river", role: .user), Message("OK", role: .assistant)]
        let stop = [Message("Switch to a new topic.", role: .user), Message("Sure", role: .assistant)]
        let id = past[0].id
        let recall = TaskContext.select("Tell me more about Cedar brewing", turns: [past,stop][...], recent: [], hits: [id], gap: false)
        #expect(!recall.suppressed.contains(id))
        let generic = TaskContext.select("How deep is a river?", turns: [past][...], recent: [], hits: [id], gap: false)
        #expect(generic.quotes.isEmpty)
        let scoped = [Message("Account: Coral\nLimit: 90\nAccount: Linen\nLimit: 74", role: .user), Message("OK", role: .assistant)]
        let edit = [Message("Correction: change limit to 85.", role: .user), Message("OK", role: .assistant)]
        let ambiguous = TaskContext.select("Continue", turns: [scoped,edit][...], recent: [], hits: [], gap: false)
        #expect(!ambiguous.quotes.contains { $0.text.contains("Coral") })
    }

    @Test func borderingChoiceAndOmissions() {
        let menu = [Message("给两个版式", role: .user), Message("A. 留白\nB. 通栏", role: .assistant)]
        let pick = [Message("选择：第二项", role: .user), Message("收到", role: .assistant)]
        let view = TaskContext.select("继续", turns: [menu,pick][...], recent: Set(pick.map(\.id)), hits: [], gap: false)
        #expect(view.quotes.contains { $0.original.id == menu[1].id && $0.text == menu[1].text })
        #expect(!view.quotes.contains { $0.original.id == pick[0].id })
        let text = "任务：议程\n" + String(repeating: "会议背景。", count: 96) + "\n限制：10 分钟，除非另行确认"
        let task = [Message(text, role: .user), Message("收到", role: .assistant)]
        let excerpt = TaskContext.select("继续", turns: [task][...], recent: [], hits: [], gap: false)
        #expect(excerpt.quotes.first?.text.contains("…") == true)
        for query in ["刚才呢？", "继续。", "按第二项", "Continue", "Use the last one"] {
            #expect(TaskContext.select(query, turns: [], recent: [], hits: [], gap: true).clarify)
        }
        for query in ["麻烦再看一下刚才的建议", "Can you repeat what the previous reply offered?", "前一轮的备选有哪些？"] {
            #expect(TaskContext.select(query, turns: [], recent: [], hits: [], gap: true).clarify)
        }
        #expect(!TaskContext.select("回看最初的两个方案", turns: [], recent: [], hits: [], gap: true).clarify)
    }
}

extension TaskContextTests {
    @Test func adjacentDefinitionRequiresTheOriginalSelectionAndItsParents() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let opening = try await chat.reply("讨论台灯底座", answer: "请给出要求")
        try await roll(chat, from: 0)
        let menu = try await chat.reply("给两款台灯底座", answer: "甲为陶土，乙为玻璃")
        #expect(menu.plan.trace.localHistory?[opening.claim.run.id] != nil)
        let choice = try await chat.reply("决定：取乙。\n数量：11 件\n颜色：冷灰", answer: "明白")
        try await roll(chat, from: 10)
        try await chat.reply("更正：数量换成 22 件，其他不变。", answer: "已读")
        try await roll(chat, from: 20)
        let claim = try await chat.submit("继续", peer: true)
        let plan = try await chat.plan(claim)
        let blocks = plan.input.blocks.filter { $0.kind == .history }
        #expect(blocks.contains { $0.text == "甲为陶土，乙为玻璃" && $0.label.contains("assistant") })
        let selected = blocks.map(\.text).joined()
        #expect(selected.contains("取乙") && selected.contains("冷灰") && selected.contains("22 件"))
        #expect(!selected.contains("11 件"))
        let snapshot = await chat.service.store.snapshot()
        let history = ChatHistory(snapshot, chat: snapshot.app.chats[0], before: snapshot.app.chats[0].messages.count - 1,
                                  work: claim.run, local: true)
        #expect(!history.earlier.contains { $0.id == menu.claim.run.id })
        #expect(history.search("玻璃").isEmpty)
        #expect(!MemoryWorkspaceAdapter.canReference(menu.claim.run.id, in: snapshot))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        for root in [opening, menu, choice] {
            var revoked = snapshot
            revoked.context.traces[root.claim.run.id] = nil
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        }
        try await chat.complete(claim, plan)
        let committed = await chat.service.store.snapshot()
        let cite = try #require(plan.trace.sources.first { $0.location.id == menu.claim.run.id })
        guard case let .text(value) = try committed.citation(claim.run.id, key: cite.id) else {
            Issue.record("Missing original option definition")
            return
        }
        #expect(value == "甲为陶土，乙为玻璃")
        var revoked = committed
        revoked.context.traces[choice.claim.run.id] = nil
        #expect(throws: StorageError.self) { try revoked.citation(claim.run.id, key: cite.id) }
    }
}
