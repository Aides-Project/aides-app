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
