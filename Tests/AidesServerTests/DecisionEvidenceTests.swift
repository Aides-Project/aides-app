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
        let f = chat.fixture
        let claim = try await chat.submit(question, peer: true)
        var plan = try await chat.plan(claim)
        let snapshot = await chat.service.store.snapshot()
        let ids = messages.map { $0.0 }
        for size in [f.model.contextLength, 4096] {
            var model = f.model
            model.contextLength = size
            while !ContextBudget(model: model, purpose: .reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let history = plan.input.blocks.filter { $0.kind == .history }
            let sources = plan.trace.sources.filter { ids.contains($0.location.id) }
            #expect(sources.map(\.location.id) == ids)
            #expect(sources.allSatisfy { $0.label.contains("user") && $0.location.version > 0 })
            #expect(sources.filter { $0.label.contains("requested version") }.map(\.location.id) == [requested])
            #expect(sources.first { $0.location.id == rollback }?.label.contains("rollback request") == true)
            for (id, text) in messages {
                let ref = sources.first { $0.location.id == id }?.id
                #expect(history.contains { $0.citation == ref && $0.text == text })
            }
            #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(snapshot)
            for id in ids {
                var revoked = snapshot
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(id, true)), device: f.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
        }
        var shrunk = plan
        while try shrunk.trimOptional() {
            let remaining = shrunk.trace.sources.filter { ids.contains($0.location.id) }
            #expect(remaining.isEmpty || remaining.map(\.location.id) == ids)
        }
        try await chat.complete(claim, plan)
        let state = await chat.service.store.snapshot()
        for (id, text) in messages {
            let citation = try #require(plan.trace.sources.first { $0.location.id == id })
            guard case let .text(original) = try state.citation(claim.run.id, key: citation.id) else {
                Issue.record("Expected a reopenable history source")
                return
            }
            #expect(original == text)
        }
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
        let plan = try await chat.plan(claim)
        let selected = plan.trace.sources.filter { $0.kind == .history }
        let accepted = selected.filter { $0.label.contains("adoption") }
        if ending == "我采纳你的建议。" || ending == "I adopt your recommendation." {
            #expect(accepted.map(\.location.id) == [response.claim.origin])
            let ids = [design.claim.origin, design.claim.run.id, response.claim.origin]
            #expect(selected.filter { ids.contains($0.location.id) }.map(\.location.id) == ids)
            #expect(plan.input.blocks.contains { $0.text == proposal && $0.label.contains("unverified") })
            #expect(plan.input.blocks.contains { $0.text == ending && $0.label.contains("user") })
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            var state = await chat.service.store.snapshot()
            try policy.validate(state)
            try state.editMemory(.init(state.contextRevision ?? 0, .exclude(response.claim.origin, true)), device: f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(state) }
        } else {
            #expect(accepted.isEmpty)
        }
        #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty)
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
    func tightTemplateKeepsTheRealProposalAndTheResponseTogether(_ choice: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let prompt = "Suggest a coating for lattice DH57."
        let proposal = "I suggest coating AQ56 for lattice DH57."
        let first = try await chat.reply(prompt, answer: proposal)
        let last = try await chat.reply(choice, peer: true, answer: String(repeating: "Paint drying tips. ", count: 360))
        let claim = try await chat.submit("What did I decide about coating for lattice DH57?")
        var plan = try await chat.plan(claim)
        let before = plan.input.history.map(\.text)
        #expect(before.prefix(3).elementsEqual([prompt, proposal, choice]))
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
        let blocks = plan.input.blocks.filter { $0.kind == .history }
        #expect(blocks.map(\.text) == [prompt, proposal, choice])
        #expect(blocks.map { $0.label.contains("assistant") } == [false, true, false])
        #expect(blocks.first(where: { $0.text == proposal })?.label.contains("unverified") == true)
        // Keep paraphrases in the user's own words. Only the wholly
        // explicit response gets a host indication of requested adoption.
        #expect(blocks.contains { $0.label.contains("adoption") } == (choice == "我采纳你的建议。"))
        let state = await chat.service.store.snapshot()
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(state)
        for id in [first.claim.origin, last.claim.origin] {
            var revoked = state
            try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(id, true)), device: f.peer)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        }
        try await chat.complete(claim, plan)
        let saved = await chat.service.store.snapshot()
        let source = try #require(plan.trace.sources.first { $0.location.id == first.claim.run.id })
        guard case let .text(text) = try saved.citation(claim.run.id, key: source.id) else {
            Issue.record("The proposal must reopen the assistant's original reply.")
            return
        }
        #expect(text == proposal)
        var revoked = saved
        revoked.context.requests[last.claim.run.id] = nil
        #expect(throws: StorageError.self) { try revoked.citation(claim.run.id, key: source.id) }
    }

    @Test func longAcknowledgementsDoNotDisplaceTheVersionChange() async throws {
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
        let history = plan.input.blocks.filter { $0.kind == .history }
        #expect(history.map(\.text) == texts)
        #expect(history.first?.label.contains("requested version") == true)
        #expect(history.last?.label.contains("rollback request") == true)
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
        let group = plan.trace.sources.filter { [setup.claim.origin,edit.claim.origin].contains($0.location.id) }
        #expect(group.map(\.location.id) == [setup.claim.origin, edit.claim.origin])
        #expect(group.last?.label.contains("change request") == true)
        #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty)
        #expect(!plan.input.blocks.contains { $0.kind == .progress && $0.text.contains("applied") })
    }
}

extension DecisionEvidenceTests {
    @Test(arguments: [false, true])
    func mixedRecentAdoptionControlsReplayAcrossRestart(_ exclude: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let proposal = "For the courtyard arch PL72 I suggest laminated maple."
        let design = try await chat.reply("Suggest a material for the courtyard arch PL72.", answer: proposal)
        let choice = "我采纳你的建议。"
        let accepted = try await chat.reply(choice, peer: true, answer: "收到。")
        #expect(!accepted.plan.trace.restricted)
        // Last four pairs remain in recent history, while the first pair
        // falls just outside the 24 KB boundary and requires a citation.
        for i in 0..<3 {
            try await chat.reply("Notebook page \(i)", answer: String(repeating: "Slate and sand. ", count: 510))
        }
        let claim = try await chat.submit("Which material did I choose for the courtyard arch PL72?")
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.contains { $0.sourceMessageID == accepted.claim.origin })
        let source = try #require(plan.trace.sources.first { $0.location.id == design.claim.run.id })
        #expect(source.location.position == "task/pair")
        let parents = try #require(plan.trace.localHistory)
        #expect(Set(parents.keys) == [design.claim.run.id, accepted.claim.run.id])
        var fitted = plan
        while try fitted.trimOptional() {
            let hasProposal = fitted.trace.sources.contains { $0.location.id == design.claim.run.id }
            #expect(fitted.input.history.contains { $0.sourceMessageID == accepted.claim.origin } == hasProposal)
            #expect(fitted.trace.localHistory == (hasProposal ? parents : nil))
        }
        #expect(!fitted.trace.restricted)
        let marker = "Decision summary AW36."
        try await chat.complete(claim, plan, answer: marker)
        if exclude {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .exclude(accepted.claim.origin, true)), device: f.peer)
            }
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
        #expect(body.contains(marker) == !exclude)
        if exclude {
            #expect(throws: StorageError.self) { try state.citation(claim.run.id, key: source.id) }
        } else if case .text(let text) = try state.citation(claim.run.id, key: source.id) {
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
        let plan = try await chat.plan(chat.submit(question, peer: true))
        let ids = [first.claim.origin, edit.claim.origin, undo.claim.origin]
        #expect(plan.trace.sources.map(\.location.id).filter(ids.contains) == ids)
        #expect(plan.input.blocks.contains { $0.kind == .history && $0.text == restriction })
        #expect(!plan.trace.sources.contains { $0.label.contains("requested version") })
        #expect(plan.verifiedIDs.isEmpty)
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
