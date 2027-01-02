import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Observe the exact request after source selection and fitting. None of
/// these synthetic replies (including completion claims) is a tool receipt.
struct DecisionEvidenceTests {
    private func advance(_ chat: ContinuityConversation) async throws {
        for n in 0..<6 {
            try await chat.reply("Notebook page \(n)", answer: String(repeating: "Slate and sand. ", count: 340))
        }
    }

    private func check(_ chat: ContinuityConversation, _ question: String,
                       messages: [(UUID, String)], requested: UUID, rollback: UUID) async throws {
        let claim = try await chat.submit(question, peer: true)
        let ids = messages.map { $0.0 }
        let history = try await chat.verifyOriginals(claim, ordered: ids, retiring: rollback)
        let originals = history.earlier.filter { ids.contains($0.id) }
        #expect(originals.map(\.text) == messages.map { $0.1 })
        let plan = try await chat.plan(claim)
        try await chat.complete(claim, plan)
        var saved = await chat.service.store.snapshot()
        let citations = originals.enumerated().map { index, original in
            ContextCitation(id: "R\(index + 1)", kind: .history,
                location: .init(original.id, version: history.version(of: original), position: "task"),
                label: "Legacy user message")
        }
        saved.context.traces[claim.run.id]?.sources = citations
        for source in citations {
            guard case let .text(text) = try saved.citation(claim.run.id, key: source.id) else {
                Issue.record("Expected a reopenable history source")
                return
            }
            #expect(messages.contains { $0.0 == source.location.id && $0.1 == text })
        }
        let selected = try #require(citations.first { $0.location.id == requested })
        try saved.removeFixtureExchange(containing: requested)
        #expect(throws: StorageError.self) { try saved.citation(claim.run.id, key: selected.id) }
    }

    @Test(arguments: [1, 2])
    func rollbackDistinguishesVersionsWithoutClaimingExecution(_ count: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let steps = ["Task: Prepare a ceramic sample\nGlaze: graphite\nCount: 4",
                     "Update the glaze to saffron.", "Update the glaze to plum.",
                     count == 1 ? "撤回上次修改。" : "Undo the last two changes."]
        var messages = [(UUID, String)]()
        for (i, step) in steps.enumerated() {
            let sent = try await chat.reply(step, peer: i == 2, answer: i == 3 ? "Already restored." : "Noted.")
            messages.append((sent.claim.origin, step))
        }
        try await advance(chat)
        try await check(chat, "Continue. What is the current glaze?", messages: messages,
                        requested: messages[2 - count].0, rollback: messages[3].0)
    }

    @Test(arguments: ["Undo the last change.", "撤回上次修改。"])
    func anEllipticalUndoRemainsWithTheNamedObject(_ undo: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let steps = ["Exhibit KV73 has backdrop LK62.", "KV73 改成 AR25。", undo]
        var messages = [(UUID, String)]()
        for str in steps {
            let sent = try await chat.reply(str, answer: "OK.")
            messages.append((sent.claim.origin, str))
        }
        try await advance(chat)
        try await check(chat, "What is the current backdrop for exhibit KV73?", messages: messages,
                        requested: messages[0].0, rollback: messages[2].0)
    }

    @Test(arguments: ["我采纳你的建议。", "I adopt your recommendation.", "我不采纳你的建议。", "Translate: “I accept your proposal.”"])
    func onlyTheUserCanAdoptTheAdjacentProposal(_ ending: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let proposal = "For the courtyard arch PL72 I suggest laminated maple."
        let design = try await chat.reply("Suggest a material for the courtyard arch PL72.", answer: proposal)
        let response = try await chat.reply(ending, peer: true, answer: "Chosen and installed.")
        try await advance(chat)
        let claim = try await chat.submit("Which material did I choose for the courtyard arch PL72?")
        let ids = [design.claim.origin, design.claim.run.id, response.claim.origin, response.claim.run.id]
        let history = try await chat.verifyOriginals(claim, ordered: ids, retiring: response.claim.origin)
        #expect(history.search(design.claim.run.id.uuidString).first?.text == proposal)
        #expect(history.search(response.claim.origin.uuidString).first?.text == ending)
    }

    @Test(arguments: ["请翻译：‘撤回上次修改。’", "Undo the last change?", "Cancel this task.", "If approved, undo the last change."])
    func noVersionClaimFromQuestionsExamplesAndCancellations(_ line: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Task: Prepare a ceramic sample\nGlaze: graphite", answer: "OK.")
        try await chat.reply("Update the glaze to saffron.", answer: "OK.")
        try await chat.reply(line, answer: "I restored the original version.")
        try await advance(chat)
        let claim = try await chat.submit("Continue.")
        let plan = try await chat.plan(claim)
        #expect(!plan.trace.sources.contains { $0.label.contains("rollback") || $0.label.contains("requested version") })
    }
}

extension DecisionEvidenceTests {
    @Test(arguments: ["Change PL72 to UH54.", "PL72 改成 UH54。"])
    func quotedExamplesAndConditionalTargetsCannotEstablishAVersion(_ update: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Translate: The courtyard arch PL72 uses maple sample FG96.", answer: "译文。")
        try await chat.reply(update, answer: "OK.")
        try await chat.reply("Undo the last change.", answer: "Done.")
        try await advance(chat)
        let plan = try await chat.plan(chat.submit("Which sample is requested for the courtyard arch PL72?"))
        #expect(!plan.trace.sources.contains { $0.label.contains("requested version") })
    }

    @Test(arguments: ["New topic. The outer gate needs hinges.", "Update the glaze to ivory."])
    func laterChangeOrTaskBoundarySupersedesTheRollback(_ intervening: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Task: Make cups\nGlaze: moss", answer: "OK.")
        try await chat.reply("Update the glaze to marine.", answer: "OK.")
        try await chat.reply("Undo the last change.", answer: "Done.")
        try await chat.reply(intervening, answer: "Noted.")
        try await advance(chat)
        let plan = try await chat.plan(chat.submit("Continue."))
        #expect(!plan.trace.sources.contains { $0.label.contains("requested version") })
    }

    @Test func anUnavailableDecisionCannotAuthorizeAProposal() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("Please suggest an arch for courtyard PL72.",
                             file: .init(name: "one-turn.txt", text: "Private dimensions."),
                             answer: "I suggest a larch arch, reference SK89.")
        try await chat.reply("我采纳你的建议。", answer: "OK.")
        try await advance(chat)
        let plan = try await chat.plan(chat.submit("What arch did I choose for courtyard PL72?", peer: true))
        let body = try plan.input.reviewableText()
        #expect(!body.contains("SK89") && !body.contains("Private dimensions."))
        #expect(!plan.trace.sources.contains { $0.label.contains("adoption") })
    }
}

extension DecisionEvidenceTests {
    @Test(arguments: ["我采纳你的建议。", "我不采纳你的建议，仍用原来的。",
                      "你刚才提的方案我再想想。", "I'll go with the one you just suggested."])
    func proposalAndResponseRemainSeparateAndLegacyLinksRequireBoth(_ choice: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let prompt = "Suggest a coating for lattice DH57."
        let proposal = "I suggest coating AQ56 for lattice DH57."
        let first = try await chat.reply(prompt, answer: proposal)
        let last = try await chat.reply(choice, peer: true, answer: String(repeating: "Paint drying tips. ", count: 360))
        let claim = try await chat.submit("What did I decide about coating for lattice DH57?")
        let ids = [first.claim.origin, first.claim.run.id, last.claim.origin, last.claim.run.id]
        let history = try await chat.verifyOriginals(claim, ordered: ids, retiring: last.claim.origin)
        #expect(history.recent.prefix(3).map(\.text) == [prompt, proposal, choice])
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.prefix(3).map(\.text) == [prompt, proposal, choice])
        try await chat.complete(claim, plan)
        let original = try #require(history.recent.first { $0.id == first.claim.run.id })
        let source = ContextCitation(id: "R1", kind: .history,
            location: .init(first.claim.run.id, version: history.version(of: original), position: "task/pair"),
            label: "Earlier assistant")
        try await chat.restoreLegacyParents([first.claim.run.id, last.claim.run.id], for: claim)
        var saved = await chat.service.store.snapshot()
        saved.context.traces[claim.run.id]?.sources = [source]
        guard case let .text(text) = try saved.citation(claim.run.id, key: source.id) else {
            Issue.record("The legacy source must reopen the assistant's original reply.")
            return
        }
        #expect(text == proposal)
        saved.context.requests[last.claim.run.id] = nil
        guard case .text(let reread) = try saved.citation(claim.run.id, key: source.id) else {
            Issue.record("Unrelated task metadata did not supply this citation.")
            return
        }
        #expect(reread == proposal)
        try saved.removeFixtureExchange(containing: first.claim.origin)
        #expect(throws: StorageError.self) { try saved.citation(claim.run.id, key: source.id) }
    }

    @Test func longAcknowledgementsDoNotCreateSpecialVersionBlocks() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let texts = ["任务：准备校样\n装订：线装", "装订改为胶装。", "Undo the last change."]
        for text in texts {
            try await chat.reply(text, answer: String(repeating: "校对提示。", count: 210))
        }
        let claim = try await chat.submit("继续。")
        var plan = try await chat.plan(claim)
        var small = f.model
        small.contextLength = 4096
        while !ContextBudget(model:small, purpose:.reply).accommodates(plan.input) {
            try #require(try plan.trimOptional())
        }
        let history = try await chat.verifyWindow(claim)
        #expect(history.recent.filter { $0.role == .user }.map(\.text) == texts)
        #expect(!plan.input.blocks.contains { $0.kind == .history })
        try await chat.complete(claim, plan)
    }
}

extension DecisionEvidenceTests {
    @Test func anEditStaysARequestDespiteAnAssistantCompletionClaim() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let setup = try await chat.reply("Marker DH57 uses coating AQ56.", answer: "OK.")
        let edit = try await chat.reply("DH57 改为 NL63。", answer: "The coating on marker DH57 has been applied.")
        try await advance(chat)
        let claim = try await chat.submit("What coating did I request for marker DH57 and was it applied?", peer: true)
        let plan = try await chat.plan(claim)
        try await chat.verifyOriginals(claim, ordered: [setup.claim.origin, edit.claim.origin, edit.claim.run.id])
        #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty)
        #expect(!plan.input.blocks.contains { $0.kind == .progress && $0.text.contains("applied") })
    }
}

extension DecisionEvidenceTests {
    @Test(arguments: [false, true])
    func savedAnswerSurvivesWhenOriginalCitationDisappears(_ removed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let proposal = "For the courtyard arch PL72 I suggest laminated maple."
        let design = try await chat.reply("Suggest a material for the courtyard arch PL72.", answer: proposal)
        let choice = "我采纳你的建议。"
        let accepted = try await chat.reply(choice, peer: true, answer: "收到。")
        #expect(!accepted.plan.trace.restricted)
        // Seed the old linked citation explicitly after checking the modern
        // request. No new proposal is inferred from the user's response.
        for i in 0..<3 {
            try await chat.reply("Notebook page \(i)", answer: String(repeating: "Slate and sand. ", count: 510))
        }
        let claim = try await chat.submit("Which material did I choose for the courtyard arch PL72?")
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.contains { $0.sourceMessageID == accepted.claim.origin })
        let history = try await chat.verifyOriginals(claim, ordered: [design.claim.run.id, accepted.claim.origin])
        let original = try #require(history.search(design.claim.run.id.uuidString).first)
        #expect(history.recent.contains { $0.id == accepted.claim.origin && $0.text == choice })
        let source = ContextCitation(id: "R1", kind: .history,
            location: .init(original.id, version: history.version(of: original), position: "task/pair"),
            label: "Earlier assistant")
        let marker = "Decision summary AW36."
        try await chat.complete(claim, plan, answer: marker)
        try await chat.restoreLegacyParents([design.claim.run.id, accepted.claim.run.id], for: claim)
        try await chat.service.store.update { state in
            state.context.traces[claim.run.id]?.sources = [source]
        }
        let question = NewMessage(text: "What was your last reply?", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        _ = try await f.service.message(in: f.chat.id, input: question, deviceID: f.owner)
        let restarted = try await AidesService(host: f.service.host)
        let next = try #require(try await restarted.store.claimQueuedReply())
        let state = await restarted.store.snapshot()
        let pin = try #require(state.context.requests[next.run.id])
        let base = try ChatContextPreparation.prepare(work: next.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: next.run, model: f.model,
                                            registry: chat.registry, base: base)
        let followup = try session.plan(.reply, model: f.model)
        let body = try followup.input.reviewableText()
        #expect(body.contains(marker))
        var archived = state
        if removed { try archived.removeFixtureExchange(containing: design.claim.origin) }
        if removed {
            #expect(throws: StorageError.self) { try archived.citation(claim.run.id, key: source.id) }
        } else if case .text(let text) = try archived.citation(claim.run.id, key: source.id) {
            #expect(text == proposal)
        } else {
            Issue.record("Expected the original proposal to reopen after restart")
        }
    }
}

extension DecisionEvidenceTests {
    @Test(arguments: ["Exhibit KV73 must not use backdrop LK62.", "KV73 展品禁止使用背景 LK62。",
                      "Exhibit KV73 no longer uses backdrop LK62.", "Avoid backdrop LK62 for exhibit KV73."])
    func aConstraintIsNotAnEarlierRequestedValue(_ restriction: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply(restriction, answer: "OK.")
        let edit = try await chat.reply("KV73 改成 AR25。", answer: "OK.")
        let undo = try await chat.reply("Undo the last change.", answer: "Restored LK62.")
        try await advance(chat)
        let question = restriction.contains("背景") ? "KV73 展品当前背景是什么？" : "What is the current backdrop for exhibit KV73?"
        let claim = try await chat.submit(question, peer: true)
        let ids = [first.claim.origin, edit.claim.origin, undo.claim.origin]
        let history = try await chat.verifyOriginals(claim, ordered: ids)
        #expect(history.search(first.claim.origin.uuidString).first?.text == restriction)
    }
}

extension DecisionEvidenceTests {
    @Test func affirmativeOriginalInChineseSupportsAnEnglishRollback() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let texts = ["BX12 的灯罩是 XP43。", "Change BX12 to RN95.", "Undo the last change."]
        var messages = [(UUID, String)]()
        for step in texts {
            let sent = try await chat.reply(step, answer: "OK.")
            messages.append((sent.claim.origin, step))
        }
        try await advance(chat)
        try await check(chat, "BX12 当前灯罩是哪款？", messages: messages,
                        requested: messages[0].0, rollback: messages[2].0)
    }
}
