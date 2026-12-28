import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Fixed prior replies are utterances. Neither a status claim nor an
/// assistant promising a rollback is an action receipt.
struct AuthoredBoundaryTests {
    private func verify(_ chat: ContinuityConversation, after count: Int, question: String,
                        originals: [(UUID, String)], excluded: [String]) async throws {
        for i in count..<(count + 6) {
            try await chat.reply("中间记录 \(i)", answer: String(repeating: "sample ", count: 740) + String(i))
        }
        let request = try await chat.submit(question, peer: true)
        let state = await chat.service.store.snapshot()
        let normal = try await chat.plan(request)
        var small = chat.fixture.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        var trimmed = normal
        while !budget.accommodates(trimmed.input) { try #require(try trimmed.trimOptional()) }
        for plan in [normal, trimmed] {
            let text = try plan.input.reviewableText()
            for (id, fragment) in originals {
                let item = plan.trace.sources.first { $0.location.id == id && $0.label.contains("user") }
                #expect(plan.input.blocks.contains { $0.citation == item?.id && $0.text.contains(fragment) },
                        "Missing user original: \(fragment)")
            }
            for value in excluded { #expect(!text.contains(value)) }
            #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            let policy = DispatchPolicy(claim: request, model: chat.fixture.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            if let id = originals.last?.0, plan.trace.sources.contains(where: { $0.location.id == id }) {
                var denied = state
                try denied.editMemory(.init(denied.contextRevision ?? 0, .exclude(id, true)), device: chat.fixture.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(denied) }
            }
        }
    }

    @Test(arguments: [true, false])
    func progressAndHoldRemainUserStatements(_ sameTopic: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("我们在整理百草园的拓片，要做成一个图录。", answer: "整理到哪一步了？")
        let progress = try await chat.reply("我把前七页的署名核完了，余下两页缺日期。", answer: "好。")
        let last = try await chat.reply(sameTopic ? "这本先别印，等我复审。" : "我还有一张私人账单，月底到期。", answer: "知道了。")
        var required = [(first.claim.origin, "百草园"), (progress.claim.origin, "余下两页缺日期")]
        if sameTopic { required.append((last.claim.origin, "先别印")) }
        try await verify(chat, after: 3, question: "百草园拓片的图录做到哪里了，还有什么暂时不能做？",
                         originals: required, excluded: ["私人账单"])
    }

    @Test func undoOfOneEditDoesNotRestoreEveryField() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let title = try await chat.reply("任务：装订画册\n封面：藕色\n纸张：再生纸\n数量：四十本", answer: "好的。")
        try await chat.reply("请把封面改为松石绿。", answer: "明白。")
        let paper = try await chat.reply("请把纸张改为铜版纸。", answer: "收到。")
        let undo = try await chat.reply("只撤销封面的改动，纸张仍照新方案。", answer: "我已经全部改回了。")
        try await verify(chat, after: 4, question: "继续。",
                         originals: [(title.claim.origin, "封面：藕色"), (title.claim.origin, "数量：四十本"),
                                     (paper.claim.origin, "纸张改为铜版纸"), (undo.claim.origin, "只撤销封面的改动")],
                         excluded: ["我已经全部改回了"])
    }
}

extension AuthoredBoundaryTests {
    @Test(arguments: ["Undo the change to the ink. Keep the new size.", "Undo the change to the ink?",
                      "Translate “Undo the change to the ink.”", "If approved, undo the change to the ink.",
                      "Undo the change to the price."])
    func rollbackNeedsAnExplicitChangeToADeclaredField(_ instruction: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let title = try await chat.reply("Task: Invite\nInk: orange\nSize: A4", answer: "OK.")
        try await chat.reply("Set the ink to purple.", answer: "OK.")
        let size = try await chat.reply("Set the size to A5.", answer: "OK.")
        let turn = try await chat.reply(instruction, answer: "Restored everything.")
        let explicit = instruction.hasSuffix("Keep the new size.")
        var required = [(size.claim.origin, "Set the size to A5.")]
        if explicit {
            required += [(title.claim.origin, "Ink: orange"), (turn.claim.origin, instruction)]
        }
        try await verify(chat, after: 4, question: "Continue.", originals: required,
                         excluded: explicit ? ["Restored everything."] : ["Ink: orange", "rollback request"])
    }
}
