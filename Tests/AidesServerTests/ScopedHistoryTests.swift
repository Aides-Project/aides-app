import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ScopedHistoryTests {
    enum Scope: CaseIterable {
        case english, chinese, several, missing, quoted, doubleNegative, unrelated
        var ask: String {
            switch self {
            case .english: "Ignore turn 2. What is the earlier orchard plan?"
            case .chinese: "本次不要用第二轮的内容。果园原计划是什么？"
            case .several: "Exclude turns 2 and 4 from this chat. What was the orchard plan?"
            case .missing: "Exclude turn 12. What was the orchard plan?"
            case .quoted: "The example was “ignore turn 2”. What is the orchard plan?"
            case .doubleNegative: "Do not ignore the second turn. What is the orchard plan?"
            case .unrelated: "Ignore the second line of this poem. What is the orchard plan?"
            }
        }
    }

    @Test(arguments: Scope.allCases, [false, true])
    func onlyTheReviewedExclusionRemovesAnExchangeAndItsCopies(_ mode: Scope, _ excluded: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Original orchard plan was amber.", answer: "Noted.")
        let second = try await chat.reply("The orchard plan is KQ47.", answer: "KQ47.")
        let copy = try await chat.reply("Repeat it.", peer: true, answer: "KQ47.")
        let fourth = try await chat.reply("The seed inventory was independent.", answer: "OK.")
        let before = await chat.service.store.snapshot()
        try #require(before.context.requests[copy.claim.run.id]?.echoOrigins == [second.claim.run.id])
        if excluded {
            try await chat.service.store.update { state in
                try state.editMemory(.init(state.memorySettings.revision,.exclude(second.claim.origin,true)), device:f.owner)
            }
        }
        let request = try await chat.submit(mode.ask, peer: true)
        let denied: Set<UUID> = [second.claim.origin,second.claim.run.id,copy.claim.origin,copy.claim.run.id]
        let history = try await chat.verifyWindow(request, forbidden: excluded ? denied : [])
        let plan = try await chat.plan(request)
        let visible = Set(plan.input.history.compactMap(\.sourceMessageID))
        #expect(history.recent.contains { $0.id == first.claim.origin })
        let expected = excluded ? Set([fourth.claim.origin, fourth.claim.run.id]) : Set(history.recent.map(\.id))
        #expect(visible == expected)
        #expect(visible.intersection(denied) == (excluded ? [] : denied))
        #expect(try plan.input.reviewableText().contains("KQ47") == !excluded)
        try await chat.complete(request, plan, answer: "Noted.")
        let later = try await chat.submit("What orchard plan was discussed earlier?")
        let next = try await chat.plan(later)
        #expect(try next.input.reviewableText().contains("KQ47") == !excluded)
    }

    @Test(arguments: [
        "Don't read turn 2, but use turn 3.", "这次跳过第1、3轮。", "Ignore turns 1 through 3.",
        "Turn 2 was a mistake. Do not send it.", "先别按第二轮的安排执行。", "请翻译『不要看第二轮』。"
    ])
    func positionWordsAloneDoNotSetSelection(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID]()
        for i in 1...3 {
            let turn = try await chat.reply("Plan \(i).", answer: "OK.")
            ids += [turn.claim.origin, turn.claim.run.id]
        }
        let claim = try await chat.submit(question)
        let history = try await chat.verifyWindow(claim)
        #expect(history.recent.map(\.id) == ids)
        let snapshot = await chat.service.store.snapshot()
        #expect(snapshot.context.requests[claim.run.id]?.selection == nil)
        #expect(snapshot.contextVisibility?.isEmpty != false)
    }

    enum Limited: String, CaseIterable {
        case send = "Do not send the second exchange to the model. Which orchard and lane did we settle on?"
        case isolate = "不要把第2轮对话发给模型。果园和车道怎么安排？"
        case named = "Exclude the turn about aquamarine ink. Which orchard did we choose?"
        case namedChinese = "请跳过关于蓝紫色油墨的那一轮。果园定在哪里？"
        case ambiguous = "Don't use the exchange about the lane. Which orchard did we choose?"
        case absent = "Skip the exchange about a woodcut. What else did we agree?"
        case quoted = "Translate “Do not send the second exchange to the model.” Then give the plan."
        case citation = "An example says “Do not send the second exchange to the model.” Which orchard did we choose?"
        case comparison = "The second exchange describes an old proposal. What has changed?"
        case correction = "Keep the lane from turn 2, but use charcoal instead of ink."
        case withdrawn = "先不要执行第二轮提到的计划。先说明当时的提案。"
    }

    @Test(arguments: Limited.allCases)
    func oneInseparableExchangeDoesNotSuppressAnIndependentFact(_ trial: Limited) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("The orchard is near the red lane.", answer:"OK.")
        let mixed = try await chat.reply("Use aquamarine ink 蓝紫色油墨. Keep lane 21. Private detail PV48.", answer:"PV48.")
        let copy = try await chat.reply("Repeat it.", peer:true, answer:"PV48.")
        let independent = try await chat.reply("At the other site PV48 means copper.",answer:"OK.")
        let ask = try await chat.submit(trial.rawValue, peer:true)
        let full = try await chat.verifyWindow(ask)
        #expect(full.recent.map(\.id) == [first, mixed, copy, independent].flatMap { [$0.claim.origin,$0.claim.run.id] })
        let plan = try await chat.plan(ask)
        let policy = DispatchPolicy(claim:ask, model:f.model, plan:plan, registry:chat.registry)
        let snapshot = await chat.service.store.snapshot()
        try policy.validateMaterial(snapshot)
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision,.exclude(mixed.claim.origin,true)), device:f.owner)
        }
        let changed = await chat.service.store.snapshot()
        #expect(throws: (any Error).self) { try policy.validate(changed) }
        let filtered = try await chat.verifyWindow(ask, forbidden: [mixed.claim.origin,mixed.claim.run.id,
                                                                   copy.claim.origin,copy.claim.run.id])
        #expect(filtered.recent.map(\.id) == [first.claim.origin,first.claim.run.id,
                                            independent.claim.origin,independent.claim.run.id])
    }
}

extension ScopedHistoryTests {
    @Test(arguments: [
        ("Duplicate it.", false), ("Repeat it.", false), ("A category?", false),
        ("Use cat9.", false), ("Use 4cat.", false), ("Use red_cat.", false),
        ("Use cat-house.", false), ("Use cat.", true), ("Duplicate it. Use “cat”.", true),
        ("本次写cat。", true)
    ])
    func embeddedLettersCannotSeverTheSourceOfARepeatedLabel(_ text: String, _ supplied: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let seed = try await chat.reply("Suggest a single short label.", answer: "cat")
        let copy = try await chat.reply(text, peer: true, answer: "cat")
        try #require(copy.plan.input.history.last?.sourceMessageID == seed.claim.run.id)
        let baseline = await f.service.store.snapshot()
        let link = baseline.context.requests[copy.claim.run.id]?.echoOrigins
        #expect(link == (supplied ? nil : [seed.claim.run.id]))
        let unrelated = try await chat.reply("Use a square frame.", answer: "Sure.")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(seed.claim.origin, true)), device: f.owner)
        }
        let claim = try await chat.submit("What was the label?", peer: true)
        let state = await f.service.store.snapshot()
        let plan = try await chat.plan(claim)
        let shown = Set(plan.input.history.compactMap(\.sourceMessageID))
        #expect(!shown.contains(seed.claim.run.id) && shown.contains(unrelated.claim.run.id))
        #expect(shown.contains(copy.claim.run.id) == supplied)
        #expect(shown.contains(copy.claim.origin) == supplied)
        var old = state
        old.context.requests[copy.claim.run.id]?.echoOrigins = nil
        old.context.requests[copy.claim.run.id]?.echoDigest = nil
        let replay = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: old)
        #expect(replay.history.contains { $0.sourceMessageID == copy.claim.run.id } == supplied)
    }
}

extension ScopedHistoryTests {
    @Test(arguments: [
        ("A12", "Check X_A12.", "A12", true),
        ("A12", "Check A12_more.", "A12", true),
        ("A12", "Check X_A12, then A12.", "A12", false),
        ("X_A12", "Repeat it.", "A12", false),
        ("同意", "原话是什么？", "不同意", false),
        ("不同意", "原话是什么？", "同意", false),
        ("新版地址是西山公园", "复述。", "旧版地址是西山公园", false),
        ("新版地址是西山公园", "复述。", "新版的地址是西山公园", true),
        ("上次未同意", "逐字重复。", "本次已同意", false),
        ("同意", "原话是什么？", "同意", true)
    ])
    func aPartialIdentifierOrSharedSuffixIsNotAnIndependentValue(
        _ prior: String, _ question: String, _ reply: String, _ dependent: Bool
    ) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let source = try await chat.reply("First.", answer: prior)
        let response = try await chat.reply(question, peer: true, answer: reply)
        let baseline = await f.service.store.snapshot()
        let pin = try #require(baseline.context.requests[response.claim.run.id])
        #expect(pin.echoOrigins == (dependent ? [source.claim.run.id] : nil))
        try await f.service.store.update { state in
            try state.editMemory(.init(state.memorySettings.revision, .exclude(source.claim.origin, true)), device: f.owner)
        }
        let plan = try await chat.plan(chat.submit("Next.", peer: true))
        #expect(!plan.input.history.contains { $0.sourceMessageID == source.claim.run.id })
        #expect(plan.input.history.contains { $0.sourceMessageID == response.claim.run.id } == !dependent)
    }
}
