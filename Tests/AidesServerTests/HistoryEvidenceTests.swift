import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HistoryEvidenceTests {
    private func shift(_ chat: ContinuityConversation, _ offset: Int) async throws {
        for n in offset..<(offset + 5) {
            try await chat.reply("Progress \(n)", answer: String(repeating: "log ", count: 1300) + String(n))
        }
    }

    @Test(arguments: [0, 1, 2])
    func completeQualifiedHitSurvivesFittingAndReopening(_ position: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let sentence = "箱号 LH-341 的冷藏上限不是 18°C，而是 6°C，唯独返程不得低于 4°C。"
        let distractor = String(repeating: "普通包裹在干燥处存放，限温 18°C。\n", count: 90)
        var paragraphs = [distractor, distractor]
        paragraphs.insert(sentence, at: position)
        let source = paragraphs.joined(separator: "\n")
        let seed = try await chat.reply(source, answer: source)
        try await shift(chat, 0)
        let claim = try await chat.submit("LH-341 返程温度是多少？", peer: true)
        let base = try await chat.plan(claim)
        var plan = base
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
        for candidate in [base, plan] {
            let delivered = try candidate.input.reviewableText()
            #expect(delivered.contains(sentence), "position \(position)")
            #expect(delivered.components(separatedBy: sentence).count == 2)
            let cites = candidate.trace.sources.filter { $0.kind == .history }
            #expect(cites.map(\.location.id) == [seed.claim.origin])
            #expect(cites.first?.location.position.isEmpty == false)
            #expect(cites.first?.location.position.contains("LH-341") == false)
            #expect(candidate.trace.localHistory?[seed.claim.run.id] != nil)
            #expect(candidate.trace.estimatedBytes == (try candidate.input.inputBytes()))
        }
        let state = await chat.service.store.snapshot()
        let policy = DispatchPolicy(claim: claim, model: small, plan: plan, registry: chat.registry)
        var changed = state
        changed.app.chats[0].messages[0] = Message("Other", role: .user, id: seed.claim.origin)
        let fitted = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try fitted.validate(state)
        #expect(throws: ApprovalExpired.self) { try fitted.validate(changed) }
        #expect(policy.plan.input.history.count.isMultiple(of: 2))
        try await chat.complete(claim, plan)
        let final = await chat.service.store.snapshot()
        if let key = plan.trace.sources.first?.id, case let .text(value) = try final.citation(claim.run.id, key: key) {
            #expect(value == source)
        }
        let follow = try await chat.reply("继续")
        #expect(follow.plan.input.history.last?.sourceMessageID == claim.run.id)
    }

    @Test(arguments: [true, false])
    func directCurrentFieldAndOriginal(_ english: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let title = english ? "Task: printing labels\nInk: A67\nWidth: 90 mm" : "任务：制作铭牌\n油墨：A67\n宽度：90 毫米"
        let correction = english ? "Correction: change ink to H23, keep the rest." : "更正：油墨改为 H23，其他不变。"
        let initial = try await chat.reply(title, answer: "OK")
        try await shift(chat, 1)
        let edit = try await chat.reply(correction, answer: "OK")
        try await shift(chat, 10)
        let sent = try await chat.reply(english ? "What is the current ink?" : "现在有效的油墨是哪种？", answer: "Check")
        let text = try sent.plan.input.reviewableText()
        #expect(text.contains(correction))
        #expect(!text.contains("A67"))
        #expect(sent.plan.trace.sources.contains { $0.location.id == edit.claim.origin })
        let past = try await chat.reply(english ? "What was the original ink?" : "最初的油墨是什么？")
        #expect(past.plan.trace.sources.contains { $0.location.id == initial.claim.origin })
        #expect(try past.plan.input.reviewableText().contains("A67"))
    }

    @Test func actualLookupPreviewExpansionAndRetryUseTheSearchedText() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try LookupFixture(root)
        let evidence = "FROST-918 must stay below 12 degrees except during transit."
        let source = Message(String(repeating: "A blank row.\n", count: 480) + evidence, role: .user)
        f.state.app.chats[0].messages.insert(source, at: 0)
        var turn = try await f.session()
        _ = try turn.plan(.lookup, model: f.model)
        _ = try await turn.evaluate(#"{"requests":[{"op":"search_history","query":"FROST-918"}]}"#, latest: fixedState(f.state))
        let catalog = try turn.plan(.lookup, model: f.model)
        #expect(try catalog.input.reviewableText().contains("FROST-918"))
        _ = try await turn.evaluate(#"{"requests":[{"op":"read_history","handle":"h1"}]}"#, latest: fixedState(f.state))
        let checkpoint = try turn.evidence()
        #expect(!String(decoding: try AppJSON.encoder().encode(checkpoint), as: UTF8.self).contains("FROST-918"))
        var resumed = try await f.retry(from: checkpoint, consumed: 2)
        let before = try turn.plan(.reply, model: f.model)
        let after = try resumed.plan(.reply, model: f.model)
        for plan in [before, after] {
            #expect(try plan.input.reviewableText().contains(evidence))
            #expect(plan.trace.sources.filter { $0.location.id == source.id }.count == 1)
            #expect(plan.trace.restricted && plan.trace.localHistory == nil)
        }
        #expect(before.trace.sources.map(\.location) == after.trace.sources.map(\.location))
    }

    @Test func simpleContinuationDoesNotDiscoverWorkspace() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("任务：整理名册\n限制：本地整理")
        for text in ["这是我们上次选好的方案，照着继续。", "按之前的安排继续", "Continue with the previous plan."] {
            let claim = try await chat.submit(text)
            let state = await chat.service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
            var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                                registry: chat.registry, base: base)
            #expect(!session.needsLookup, "unrequested discovery: \(text)")
            try await chat.complete(claim, session.plan(.reply, model: f.model))
        }
    }
}
