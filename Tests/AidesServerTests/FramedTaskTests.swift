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
        let history = try await chat.verifyWindow(claim)
        let matched = try #require(history.search("RK81").first)
        #expect(matched.id == sent.claim.origin && matched.text == original)
        #expect(!history.recent.contains { $0.id == matched.id })
        var revoked = await chat.service.store.snapshot()
        try revoked.removeFixtureExchange(containing: sent.claim.origin)
        let thread = try #require(revoked.app.chats.first { $0.id == f.chat.id })
        let idx = try #require(thread.messages.firstIndex { $0.id == claim.origin })
        #expect(ChatHistory(revoked, chat:thread, before:idx, work:claim.run, local:true).search("RK81").isEmpty)
    }

    @Test(arguments: [
        "As of today, what was the second option?", "截至今天，上轮第二项是什么？",
        "Which was second on the very first list?", "请回看最初清单，第二项是什么？"
    ])
    func aDatedQuestionDoesNotChangeTheAttachmentBoundary(_ query: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("List two options", answer: "1. PA61 2. PM19")
        let file = try await chat.reply("Replace both from the file", file: .init(name: "once.txt", text: "Only once"),
                                        answer: "1. PJ39 2. PL86")
        let question = try await chat.submit(query, peer: true)
        let window = try await chat.verifyWindow(question)
        #expect(!window.previousUnavailable)
        #expect(window.recent.map(\.id) == [first, file].flatMap { [$0.claim.origin, $0.claim.run.id] })
        let plan = try await chat.plan(question)
        #expect(plan.input.attachments.isEmpty && !plan.input.history.contains { $0.text.contains("Only once") })
    }
}
