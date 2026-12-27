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
        #expect(Set(sources.map(\.location.id)) == Set([opening.claim.origin, menu.claim.run.id, pick.claim.origin, change.claim.origin]))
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
    }

    @Test func gapIsNotAnOlderMenu() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("给两个方案", answer: "第一项 A，第二项 B。")
        try await chat.reply("用资料重新列", file: .init(name: "once.txt", text: "one turn only"), answer: "第一项 C，第二项 D。")
        let follow = try await chat.reply("按第二项。")
        #expect(follow.plan.input.history.isEmpty)
        #expect(follow.plan.input.blocks.contains { $0.kind == .progress && $0.text.contains("unavailable") })
        #expect(follow.plan.trace.localHistory == nil)
        let fresh = try await chat.reply("介绍一下喜马拉雅山。")
        #expect(!fresh.plan.input.blocks.contains { $0.text.contains("unavailable") })
    }

    @Test func meaningfulGoalAndManualMemory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let task = try await chat.reply("Task: design a shelf")
        for text in ["继续。", "好", "谢谢！", "Go on."] { try await chat.reply(text) }
        let state = await chat.service.store.snapshot()
        #expect(state.context.notes[task.claim.run.id]?.status == .confirmed)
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
