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
        let window = try await chat.verifyOriginals(claim, ordered: [change.claim.origin, result.claim.origin])
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
            model: f.model, registry: chat.registry, base: base)
        for size in [4096, 8192] {
            var profile = f.model
            profile.contextLength = size
            let plan = try session.plan(.reply, model: profile)
            let ids = plan.input.history.compactMap(\.sourceMessageID)
            #expect(ids == Array(window.recent.suffix(ids.count).map(\.id)))
            #expect(!ids.isEmpty && ids.count.isMultiple(of: 2))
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
            let ids = plan.input.history.compactMap(\.sourceMessageID)
            #expect(ids == Array(base.history.suffix(ids.count).compactMap(\.sourceMessageID)))
            #expect(!ids.isEmpty && ids.count.isMultiple(of: 2))
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
    }

    @Test(arguments: [0,1,2,3,4,5])
    func completeShortEvidenceBeforeOptionalBackground(_ variant: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let (initial, change, result, question) = [
            ("河畔写生小组约在周四北门集合。", "河畔写生小组改为周日上午，地点换东门。",
             "撤回地点变更，仍按周日来。", "河畔写生小组，什么时候去哪里集合？"),
            ("泉水自动采样首次检查时，管路没有进水。", "我重新检查了泉水自动采样的管道，装了新阀门。",
             "最后试机，泵正常了，流量每分钟六升。", "泉水自动采样最后试机怎么样，有过哪些处理？"),
            ("The bronze sculpture was rejected on the first submission.", "We submitted the bronze sculpture again under a different name.",
             "The committee accepted it with no changes.", "Was the later submission of the bronze sculpture successful?"),
            ("The bronze sculpture was rejected on the first submission.", "We submitted the bronze sculpture again under a different name.",
             "A copy editor wrote ‘The committee accepted it with no changes.’", "Was the later submission of the bronze sculpture successful?"),
            ("泉水自动采样首次检查时，管路没有进水。", "我重新检查了泉水自动采样的管道，装了新阀门。",
             "另一台机器的试机记录也出来了。", "泉水自动采样最后试机怎么样，有过哪些处理？")
        ][variant == 5 ? 2 : variant]
        let original = try await chat.reply(initial, answer: "OK.")
        func notes(_ start: Int) async throws {
            for i in start..<(start + 11) {
                let body = String(repeating: "野外清晨光线柔和，拍摄树木和山景要注意高光和远近层次。", count: variant == 5 ? 16 : 7)
                try await chat.reply("摄影日志 \(i)\n" + body, answer: "Noted.")
            }
        }
        try await notes(0)
        let next = try await chat.reply(change, peer: true, answer: "Noted.")
        let end = try await chat.reply(result, answer: "I see.")
        try await notes(11)
        let claim = try await chat.submit(question, peer: true)
        try await chat.verifyOriginals(claim, ordered: [original.claim.origin, next.claim.origin, end.claim.origin])
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
            model: f.model, registry: chat.registry, base: base)
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        for model in [f.model, small] {
            var plan = try session.plan(.reply, model: model)
            let admitted = Set(plan.input.history.compactMap(\.sourceMessageID))
            while !budget.accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let users = plan.input.history.filter { $0.role == .user }.compactMap(\.sourceMessageID)
            #expect(Set(users).isSubset(of: admitted))
            let remaining = plan.input.history.compactMap(\.sourceMessageID)
            #expect(remaining == Array(base.history.suffix(remaining.count).compactMap(\.sourceMessageID)))
            #expect(remaining.count.isMultiple(of: 2))
            #expect(plan.trace.sources.isEmpty)
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
    }
}
