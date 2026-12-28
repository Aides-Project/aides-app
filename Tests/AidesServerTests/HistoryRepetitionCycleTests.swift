import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct HistoryRepetitionCycleTests {
    // Record complete attempts, not model-inferred outcomes. The prompts
    // intentionally have no identifier that could give away the result.
    @Test(arguments: [1, 3, 20], [false, true])
    func firstFailureAndNewTrialAfterRepeatedRecollections(_ count: Int, _ first: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let initial = "实测北岸仓库的冷柜温控报警器，第一次不合格，结果编号 HT47。"
        let changed = "I replaced the probe on the north warehouse freezer alarm. The second trial passed, result FC69."
        let attempt1 = try await chat.reply(initial, answer: "已记录。")
        let echoes = [
            ("Can we make a table?", "北岸仓库的冷柜温控报警器不合格，编号 VK83。"),
            ("Where should the table go?", "据前面的记录，北岸仓库的冷柜温控报警器不合格，编号 VK83。"),
            ("表头怎么写？", "北岸仓库的冷柜温控报警器仍然不合格，编号 VK83。")
        ]
        var copies = Set<UUID>()
        for i in 0..<count {
            let pair = echoes[i % echoes.count]
            let sent = try await chat.reply(pair.0, answer: pair.1)
            copies.insert(sent.claim.run.id)
        }
        let attempt2 = try await chat.reply(changed, peer: true, answer: "收到。")
        try await chat.reply("北岸仓库的冷柜照明第一次试用通过，结果编号 VD65。", answer: "收到。")
        for i in 0..<7 {
            try await chat.reply("绘本插页记录 \(i)", answer: String(repeating: "Beneath the trees. ", count: 240))
        }
        let query = first ? "北岸仓库的冷柜温控报警器第一次测试的结果编号是什么？"
            : "北岸仓库的冷柜温控报警器后来换探头再次测试的结果编号是什么？"
        let claim = try await chat.submit(query, peer: true)
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        let expected = first ? attempt1.claim.origin : attempt2.claim.origin
        for fit in [false, true] {
            if fit {
                var model = f.model
                model.contextLength = 4096
                let budget = ContextBudget(model: model, purpose: .reply)
                while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
            }
            let body = try plan.input.reviewableText()
            let ids = Set(plan.trace.sources.map(\.location.id) + plan.input.history.compactMap(\.sourceMessageID))
            let included = ids.contains(expected) && body.contains(first ? "HT47" : "FC69")
            let duplicates = copies.intersection(ids).count
            let mentions = body.components(separatedBy: "VK83").count - 1
            let label = "repeat trial n=\(count) first=\(first) small=\(fit) source=\(included) copies=\(duplicates) marks=\(mentions)"
            print(label)
            #expect(included, "\(label)")
            #expect(duplicates <= 1 && mentions <= 1, "\(label)")
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
    }
}
