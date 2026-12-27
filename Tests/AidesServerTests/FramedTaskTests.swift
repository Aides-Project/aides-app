import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct FramedTaskTests {
    @Test(arguments: ["译文", "通知", "英文", "示例", "实际", "查回"])
    func preserveTheUserRequestAroundSuppliedLines(_ sample: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let intro: String
        switch sample {
        case "通知": intro = "请帮我润色这段通知，只改措辞。"
        case "英文": intro = "Translate this request into French:"
        case "示例": intro = "给文稿加一个这样的例子："
        case "实际": intro = "请记录我自己的安排。"
        default: intro = "翻译以下内容："
        }
        let body = sample == "英文" ? "Task: Deliver artwork\nRequirements: Send RK81 tonight" :
            "任务：递送画稿\n要求：今晚寄出 RK81。"
        let original = intro + "\n" + body
        let sent = try await chat.reply(original, answer: "好。")
        for i in 0..<6 {
            try await chat.reply("Entry \(i)", answer: String(repeating: "filler ", count: 740) + String(i))
        }
        let query = sample == "查回" ? "之前要翻译的画稿编号是什么？" : sample == "英文" ? "Continue." : "继续。"
        let claim = try await chat.submit(query, peer: true)
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        for size in [f.model.contextLength, 4096] {
            var model = f.model
            model.contextLength = size
            while !ContextBudget(model: model, purpose: .reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let evidence = plan.input.blocks.filter { $0.kind == .history && $0.text.contains("RK81") }
            #expect(evidence.map(\.text) == [original])
            #expect(plan.trace.sources.contains { $0.location.id == sent.claim.origin })
            #expect(!plan.input.applicationInstructions.contains("RK81"))
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            var revoked = state
            try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(sent.claim.origin, true)), device: f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        }
    }

    @Test func innerInstructionsAreNotStandaloneChoices() {
        let framed = "Review the example below:\nTask: Collect replies\nDecision: Pick option two"
        #expect(!TaskContext.hasChoice(framed))
        #expect(TaskContext.hasChoice("Task: Collect replies\nDecision: Pick option two"))
        let oversized = "Translate the following:\n" + String(repeating: "x", count: TaskContext.budget) +
            "\nTask: Print\nRequirements: deliver PT31"
        let pair = [Message(oversized, role: .user), Message("OK", role: .assistant)]
        let result = TaskContext.select("Continue", turns: [pair][...], recent: [], hits: [pair[0].id], gap: false)
        #expect(result.quotes.isEmpty)
        #expect(result.suppressed.contains(pair[0].id))
    }
}
