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

    @Test(arguments: Scope.allCases)
    func omissionPrecedesSelectionAndIsNotPermanent(_ mode: Scope) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("Original orchard plan was amber.", answer: "Noted.")
        let second = try await chat.reply("The orchard plan is KQ47.", answer: "KQ47.")
        let copy = try await chat.reply("Repeat it.", peer: true, answer: "KQ47.")
        let fourth = try await chat.reply("The seed inventory was independent.", answer: "OK.")
        let last = try await chat.reply("A path goes to the meadow.", answer: "OK.")
        let request = try await chat.submit(mode.ask, peer: true)
        let snapshot = await chat.service.store.snapshot()
        let pin = try #require(snapshot.context.requests[request.run.id])
        try #require(snapshot.context.requests[copy.claim.run.id]?.echoOrigins == [second.claim.run.id])
        let base = try ChatContextPreparation.prepare(work: request.run, model: f.model, snapshot: snapshot)
        var session = try await TurnSession(pin, latest: fixedState(snapshot), work: request.run, model: f.model,
                                            registry: chat.registry, base: base)
        let plan = try session.plan(.reply, model: f.model)
        let policy = DispatchPolicy(claim: request, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(snapshot)
        try policy.validateMaterial(snapshot)
        let messages = Set(plan.input.history.compactMap(\.sourceMessageID))
        let retained = Set(plan.trace.sources.filter { $0.kind == .history }.map(\.location.id)).union(messages)
        let limited = [.english, .chinese, .several, .missing].contains(mode)
        for id in [second.claim.origin, second.claim.run.id, copy.claim.origin, copy.claim.run.id] {
            #expect((session.history.order[id] == nil) == limited)
            #expect(retained.contains(id) == !limited)
        }
        #expect(try plan.input.reviewableText().contains("KQ47") == !limited)
        #expect(retained.contains(first.claim.origin) == (mode != .missing))
        #expect(retained.contains(fourth.claim.origin) == (mode != .missing && mode != .several))
        #expect(retained.contains(last.claim.origin) == (mode != .missing))
        if limited {
            #expect(pin.basis?.workspaceRead == nil)
            #expect(!session.needsLookup)
        }
        if mode == .missing { #expect(plan.input.applicationInstructions.contains("clarify which exchange")) }
        try await chat.complete(request, plan, answer: "Noted.")
        let later = try await chat.submit("What orchard plan was discussed earlier?")
        let next = try await chat.plan(later)
        #expect(try next.input.reviewableText().contains("KQ47"))
    }
}

extension ScopedHistoryTests {
    @Test(arguments: [
        ("Don't read turn 2, but use turn 3.", [2]),
        ("本次不要看第二轮对话，第三轮可以参考。", [2]),
        ("Please leave the previous exchange out.", [3]),
        ("这次跳过第1、3轮。", [1,3]),
        ("Ignore turns 1 through 3.", []),
        ("Do not send the 2nd exchange, but keep the first.", [2]),
        ("For this reply omit exchanges 1 and 3.", [1,3]),
        ("This turn, leave exchange 1 and 3 out.", [1,3]),
        ("第二轮不要转给模型，第三轮仍可参考。", [2]),
        ("本轮不传第二轮对话。", [2]),
        ("请不要把第二轮的计划付诸实施。", [-1]),
        ("I replaced the choice from message 2. Explain the changes.", [-1]),
        ("Do not exclude exchange 2.", [-1]),
        ("Only translate “Never share turn 2.”", [-1]),
        ("这次别参考那一轮。", []),
        ("Exclude that exchange from our chat.", []),
        ("Turn 2 was a mistake. Do not send it.", [-1]),
        ("先别按第二轮的安排执行。", [-1]),
        ("请翻译『不要看第二轮』。", [-1])
    ])
    func originalPositionsOnly(_ sample: (String, [Int])) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID]()
        for i in 1...3 {
            let turn = try await chat.reply("Plan \(i).", answer: "OK.")
            ids.append(turn.claim.origin)
        }
        let state = await chat.service.store.snapshot()
        let messages = try #require(state.app.chats.first(where: { $0.id == f.chat.id })?.messages)
        let (question, expected) = sample
        if expected == [-1] {
            #expect(TurnOmission(question) == nil)
        } else {
            let scope = try #require(TurnOmission(question))
            let removed = scope.resolve(messages[...])
            if expected.isEmpty { #expect(removed == nil) }
            else { #expect(removed == Set(expected.map { ids[$0 - 1] })) }
        }
    }

    @Test func aSelectedConflictCannotDispatchOrPersistTheExclusion() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let parent = try await chat.reply("The reserved orchard is ZB74.", answer: "ZB74.")
        _ = try await chat.reply("Different subject.", answer: "OK.")
        let before = await chat.service.store.snapshot()
        var selection = TurnSelection(revision: before.contextRevision ?? 0)
        selection.reference = parent.claim.run.id
        selection.modelID = f.model.id
        await #expect(throws: (any Error).self) {
            _ = try await chat.submit("Ignore turn 1. Summarize the rest.", peer: true, selection: selection)
        }
        let after = await chat.service.store.snapshot()
        #expect(after.runs.count == before.runs.count)
        #expect(after.includesOriginal(parent.claim.origin, through: after.app.revision))
        let later = try await chat.reply("What was the reserved orchard?", peer: true, selection: selection)
        #expect(try later.plan.input.reviewableText().contains("ZB74"))
    }
}

extension ScopedHistoryTests {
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
        let plan = try await chat.plan(ask)
        let ids = Set(plan.input.history.compactMap(\.sourceMessageID)).union(plan.trace.sources.map(\.location.id))
        // A quoted transform has its own message-only policy. The quoted
        // command must never authorize history or set a turn-specific veto.
        if trial == .quoted {
            let snapshot = await chat.service.store.snapshot()
            #expect(TurnOmission(trial.rawValue) == nil)
            #expect(snapshot.context.requests[ask.run.id]?.basis?.lookupScope == .messageOnly)
            #expect(plan.input.history.isEmpty && !plan.trace.sources.contains { $0.kind == .history })
            #expect(!plan.input.applicationInstructions.contains("clarify which exchange"))
            try await chat.complete(ask,plan,answer:"OK.")
            return
        }
        let uncertain = trial == .ambiguous || trial == .absent
        let blocked = uncertain || [.send,.isolate,.named,.namedChinese].contains(trial)
        #expect(ids.contains(first.claim.origin) == !uncertain)
        #expect(ids.contains(independent.claim.origin) == !uncertain)
        for id in [mixed.claim.origin,mixed.claim.run.id,copy.claim.origin,copy.claim.run.id] {
            #expect(ids.contains(id) == !blocked)
        }
        #expect(plan.input.applicationInstructions.contains("clarify which exchange") == uncertain)
        if blocked { #expect(try !plan.input.reviewableText().contains("Private detail")) }
        try await chat.complete(ask,plan,answer:"OK.")
    }
}

extension ScopedHistoryTests {
    enum Reference: String, CaseIterable {
        case direct = "Summarize the second exchange."
        case numbered = "Rephrase the answer from turn 2."
        case crossLanguage = "请概括第二轮的答复。"
        case quoted = "Proofread “Summarize the second exchange.”"
        case independent = "Use these new details to describe a different exhibit. The theme is wild animals."
        case other = "Summarize turn 1."
    }

    @Test(arguments: Reference.allCases)
    func omitAnExplicitTransformationWithoutTextualOverlap(_ sample: Reference) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let kept = try await chat.reply("We display a map of the coast.", answer: "OK.")
        let original = try await chat.reply("The second exhibit presents owls and moths.", answer: "夜行动物。")
        let separate = try await chat.reply("The queue starts outside.", answer: "OK.")
        let derived = try await chat.reply(sample.rawValue, peer:true, answer:"A display of wildlife.")
        let chain = try await chat.reply("Repeat it.", answer:"A display of wildlife.")
        let reentered = try await chat.reply("An independent tour is called Wildlife.",answer:"Noted.")
        let ask = try await chat.submit("Do not use turn 2. What else was discussed?", peer:true)
        let plan = try await chat.plan(ask)
        let ids = Set(plan.input.history.compactMap(\.sourceMessageID)).union(plan.trace.sources.map(\.location.id))
        let copies = [.direct,.numbered,.crossLanguage].contains(sample)
        for pair in [kept,separate,reentered] {
            #expect(ids.contains(pair.claim.origin))
        }
        for id in [original.claim.origin,original.claim.run.id] { #expect(!ids.contains(id)) }
        for id in [derived.claim.origin,derived.claim.run.id,chain.claim.origin,chain.claim.run.id] {
            #expect(ids.contains(id) == !copies)
        }
        #expect(try plan.input.reviewableText().contains("A display of wildlife.") == !copies)
        try await chat.complete(ask,plan,answer:"OK.")
    }
}
