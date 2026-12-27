import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct OrdinalChoiceTests {
    private func pair(_ user: String, _ answer: String) -> [Message] {
        [Message(user, role: .user), Message(answer, role: .assistant)]
    }

    @Test(arguments: ["第一种。", "后一个", "Second!", "The first one.", "I’ll go with option two."])
    func onlyTheAdjacentDefinitionFollowsAnOrdinal(_ response: String) {
        let old = pair("给两款封套。", "第一款 Q3V，第二款 D6B。")
        let menu = pair("换一组纸质封套。", "First: linen H8P. Second: vellum S4L.")
        let pick = pair(response, "OK.")
        let turns = [old, pair("选第一款。", "好。"), menu, pick][...]
        for recent in [Set<UUID>(), Set(pick.map(\.id))] {
            let selection = TaskContext.select("继续。", turns: turns, recent: recent, hits: [], gap: false)
            let ids = selection.quotes.map(\.original.id)
            #expect(ids == menu.map(\.id) + (recent.isEmpty ? [pick[0].id] : []))
            if !recent.isEmpty { #expect(selection.retained.contains(pick[0].id)) }
        }
        // The local reply may need the pair. A bare answer alone cannot
        // provide a new read-planning clue.
        #expect(!TaskContext.hasChoice(response))
    }

    @Test(arguments: ["“第二个”", "第二个？", "第二个问题还没处理。", "The first one might work.",
                      "If I go with option two.", "She said “Second.”", "Not the first one."])
    func aMentionIsNotASelection(_ text: String) {
        let turns = [pair("Give me two routes.", "First A6V, second E4G."), pair(text, "OK")][...]
        let result = TaskContext.select("Continue", turns: turns, recent: [], hits: [], gap: false)
        #expect(result.quotes.isEmpty && result.retained.isEmpty)
    }

    @Test func noSearchBackThroughAnUnrelatedReplyOrGap() {
        let old = pair("给两个书签样式", "第一项 A1G，第二项 T7R。")
        let earlier = pair("选第一项。", "好。")
        let aside = pair("解释潮汐。", "海水涨落与引力有关。")
        let pick = pair("第二个", "请再给一次选项。")
        for turns in [[old, earlier, aside, pick], [pick]] {
            let result = TaskContext.select("继续", turns: turns[...], recent: [], hits: [], gap: false)
            #expect(result.quotes.isEmpty && result.retained.isEmpty)
        }
        let unavailable = TaskContext.select("继续", turns: [old, pick][...], recent: [], hits: [], gap: true)
        #expect(unavailable.clarify && unavailable.quotes.isEmpty)
    }

    @Test(arguments: [false, true])
    func rolledChoiceRequiresBothOriginals(_ once: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("给两种花纹", answer: "第一种 U7A，第二种 M3B。")
        try await chat.reply("选第一种。", answer: "好。")
        let answer = "第一种 海浪 H2R，第二种 山脊 C6D。"
        let menu = try await chat.reply("另列两种花纹", file: once ? .init(name: "once", text: "P9W") : nil,
                                        answer: answer)
        let pick = try await chat.reply("The second one.", peer: true, answer: "Noted.")
        for i in 0..<5 {
            try await chat.reply("练习 \(i)", answer: String(repeating: "note ", count: 1040) + String(i))
        }
        let claim = try await chat.submit("继续", peer: true)
        var fitted = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        let originals = [menu.claim.origin, menu.claim.run.id, pick.claim.origin]
        for length in [65536, 4096] {
            var model = f.model
            model.contextLength = length
            let budget = ContextBudget(model: model, purpose: .reply)
            while !budget.accommodates(fitted.input) { try #require(try fitted.trimOptional()) }
            let text = try fitted.input.reviewableText()
            #expect(!text.contains("P9W") && !text.contains("U7A") && !text.contains("M3B"))
            #expect(text.contains(answer) == !once)
            #expect(text.contains("The second one.") == !once)
            let ids = fitted.trace.sources.filter { $0.kind == .history }.map(\.location.id)
            #expect(ids.filter(originals.contains) == (once ? [] : originals))
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: fitted, registry: chat.registry)
            try policy.validate(state)
            if !once && ids.contains(menu.claim.run.id) {
                #expect(fitted.input.blocks.contains { $0.label.contains("assistant") && $0.text == answer })
                for source in [menu, pick] {
                    var revoked = state
                    revoked.context.traces[source.claim.run.id] = nil
                    #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
                }
            }
        }
    }
}
