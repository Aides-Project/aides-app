import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// A short middle decision may be in the rolling transcript even though
/// matching the first attempt already filled a search slot.
struct MiddleHistoryTests {
    @Test(arguments: [true, false])
    func separateShortOriginalsFitBeforeLengthyUnrelatedEntries(_ english: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("The hillside cable car stopped in the first trial.", answer: "Noted.")
        func background(_ range: Range<Int>) async throws {
            for day in range {
                let notes = String(repeating: "白雾笼罩着草场和树林，日出时有鸟群飞过远山，薄霜在叶尖发亮。", count: 17)
                try await chat.reply("摄影周记 \(day)\n" + notes, answer: "Understood.")
            }
        }
        try await background(0..<9)
        let change = try await chat.reply("The hillside cable car now has a replacement motor.", answer: "OK.")
        let result = try await chat.reply("山坡缆车的复测结束了，满载运行平稳。", answer: "好。")
        try await background(9..<17)
        let ask = english ? "What changed on the hillside cable car? How was the next trial?"
                          : "山坡缆车换了什么，复测情况如何？"
        let claim = try await chat.submit(ask, peer: true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
            model: f.model, registry: chat.registry, base: base)
        for size in [4096, 8192] {
            var profile = f.model
            profile.contextLength = size
            let plan = try session.plan(.reply, model: profile)
            let users = plan.input.history.filter { $0.role == .user }.compactMap(\.sourceMessageID)
            #expect(users.contains(change.claim.origin))
            #expect(users.contains(result.claim.origin))
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func protectLaterAttemptBesideEarlierCitations(_ english: Bool, _ echo: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let early = english ? "The brass casting was rejected at the guild's first inspection."
                            : "上周溪岸的联络电台第一次试播没有收到回应。"
        let change = english ? "At the second inspection of the brass casting, we swapped the mould."
                             : "溪岸的联络电台重新试播，这次改用备用天线。"
        let result = english ? "It passed the inspection with no defects."
                             : "这次试播听到了对岸三次回应。"
        let ask = english ? "What happened at the second inspection of the brass casting? What was different?"
                          : "溪岸的联络电台后来试播怎么样，做法有什么不同？"
        try await chat.reply(early, answer: "OK.")
        func notes(_ start: Int) async throws {
            for i in start..<(start + 10) {
                let sentence = "Leaves on the path after rain catch reflected light and obscure the edge of each stone. "
                let user = "Sketch \(i)\n" + String(repeating: sentence, count: 14)
                try await chat.reply(user, answer: echo ? early : "Noted.")
            }
        }
        try await notes(1)
        let next = try await chat.reply(change, peer: true, answer: "Thank you.")
        let end = try await chat.reply(result, answer: "OK.")
        try await notes(11)
        let claim = try await chat.submit(ask, peer: true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let recent = Set(base.history.compactMap(\.sourceMessageID))
        #expect(recent.contains(next.claim.origin))
        #expect(recent.contains(end.claim.origin))
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
            model: f.model, registry: chat.registry, base: base)
        for size in [4096, 8192] {
            var profile = f.model
            profile.contextLength = size
            let plan = try session.plan(.reply, model: profile)
            let messages = plan.input.history.filter { $0.role == .user }
            #expect(messages.contains { $0.sourceMessageID == next.claim.origin && $0.text == change })
            #expect(messages.contains { $0.sourceMessageID == end.claim.origin && $0.text == result })
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
    }
}
