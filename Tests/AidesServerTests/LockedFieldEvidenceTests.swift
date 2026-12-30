import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Keep the current user choices distinct from a proposed replacement.
/// These are checks of the actual fitted host input, not of generated answers.
struct LockedFieldEvidenceTests {
    enum Request: CaseIterable { case current, quoteAssistant, adopted, withdrawn }
    enum Source: String { case original, edit, suggestion, adoption, withdrawal }
    private typealias Entry = (key: Source, id: UUID, text: String)

    @Test(arguments: Request.allCases, [false, true])
    func withinRecent(_ request: Request, english: Bool) async throws {
        try await exercise(request, english: english, rolled: false)
    }

    @Test(arguments: Request.allCases, [false, true])
    func outsideRecent(_ request: Request, english: Bool) async throws {
        try await exercise(request, english: english, rolled: true)
    }

    private func exercise(_ request: Request, english: Bool, rolled: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let original = english
            ? "For board game night, Birch Room is fixed unless I change it. Inez hosts at noon with grapes."
            : "诗歌小聚固定在竹窗厅，除非我明确改口。由陶然主持，上午开始，点心是桃酥。"
        let edit = english
            ? "Change only two things. Start at dusk and bring pears. Keep everything else."
            : "只改两项，时间换成傍晚，点心换成核桃糕，其余照旧。"
        let proposal = english
            ? "For board game night I suggest Willow Room as an alternative only."
            : "作为备选，我建议诗歌小聚换到青石厅。"
        let first = try await chat.reply(original, answer: english ? "Noted." : "收到。")
        let second = try await chat.reply(edit, peer: true, answer: proposal)
        var entries: [Entry] = [(.original, first.claim.origin, original), (.edit, second.claim.origin, edit),
                                (.suggestion, second.claim.run.id, proposal)]
        if request == .adopted || request == .withdrawn {
            let accept = english ? "I accept your suggestion." : "我采纳你的建议。"
            let third = try await chat.reply(accept, answer: english ? "Understood." : "明白。")
            entries.append((.adoption, third.claim.origin, accept))
        }
        if request == .withdrawn {
            let cancel = english ? "I withdraw that acceptance only. Keep both other changes." : "我只撤回刚才的采纳，另外两处更改保留。"
            let fourth = try await chat.reply(cancel, peer: true, answer: english ? "OK." : "好的。")
            entries.append((.withdrawal, fourth.claim.origin, cancel))
        }
        // The short version competes only at fitting time. The long version
        // requires source-backed history rather than native recent messages.
        let passage = "A shadow moves as sunlight reaches a sundial from different directions. " +
            "The angles between marks depend on latitude. Align the dial with true north and adjust for local solar time. "
        for n in 1...(rolled ? 6 : 16) {
            let prompt = english ? "Exercise \(n). Explain how a sundial works." : "天文练习 \(n)，解释一下日晷的原理。"
            try await chat.reply(prompt, answer: String(repeating: passage, count: rolled ? 30 : 1))
        }
        let question: String
        if request == .quoteAssistant {
            question = english ? "What alternative room did you suggest for board game night? Quote your earlier reply."
                               : "你当时给诗歌小聚建议的备选地点是什么？请引用你的原话。"
        } else {
            question = english ? "What are the final room, host, time and fruit for board game night?"
                               : "诗歌小聚最终定下的地点、主持人、时间和点心分别是什么？"
        }
        // The question itself must never promote a past message. Ordinary
        // recent dialogue still carries its original roles when available.
        let plain = try await chat.reply(question, peer: true, answer: "OK.").plan
        let ids = Set(entries.map(\.id))
        #expect(plain.trace.calls == 1 && plain.verifiedIDs.isEmpty && plain.dependencies.lookup.isEmpty)
        #expect(!plain.trace.sources.contains { $0.kind == .history || $0.location.workspaceSource != nil })
        let prior = plain.input.history.filter { message in entries.contains { $0.id == message.sourceMessageID } }
        #expect(prior.compactMap(\.sourceMessageID) == (rolled ? [] : entries.map(\.id)))
        for (message, entry) in zip(prior, entries) {
            #expect(message.role == (entry.key == .suggestion ? .assistant : .user))
            #expect(message.text.utf8.elementsEqual(entry.text.utf8))
        }

        // Select the same evidence for both questions. A peer can pick the
        // originals backwards without making an alternative a user decision.
        let snapshot = await chat.service.store.snapshot()
        let workspace = try #require(snapshot.workspaceID)
        let thread = try #require(snapshot.app.chats.first { $0.id == f.chat.id })
        let draft = OptionsRequest(thread)
        let gateway = OperationGateway(registry: chat.registry)
        func locate(_ id: UUID) async throws -> WorkspaceSource {
            let message = try #require(thread.messages.first { $0.id == id })
            let search = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: message.text, kind: .message)
            let page = try await gateway.searchWorkspace(search, caller: .page(device: f.peer, draft: draft), in: snapshot)
            return try #require(page.hits.first { $0.source.chat == thread.id && $0.source.id == id }?.source)
        }
        var picks = [WorkspaceSource]()
        for entry in entries { picks.append(try await locate(entry.id)) }
        let unselected = try await locate(first.claim.run.id)
        var choice = TurnSelection(revision: snapshot.contextRevision ?? 0)
        choice.modelID = f.model.id
        choice.workspaceSources = Array(picks.reversed())
        let claim = try await chat.submit(question, peer: true, selection: choice)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        // A v3 workspace pick is mandatory, not exclusive. Another eligible
        // reply can be opened, but is never promoted to a selected source.
        #expect(pin.permitsWorkspaceDiscovery)
        let extra = try await gateway.readWorkspace(unselected, caller: .run(pin), in: state)
        #expect(extra == (english ? "Noted." : "收到。"))
        var withdrawn = state
        try withdrawn.editMemory(.init(withdrawn.memorySettings.revision, .exclude(first.claim.origin, true)), device: f.owner)
        await #expect(throws: (any Error).self) {
            try await gateway.readWorkspace(unselected, caller: .run(pin), in: withdrawn)
        }
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let recent = Set(base.history.compactMap(\.sourceMessageID))
        try #require(rolled ? ids.isDisjoint(with: recent) : ids.isSubset(of: recent))
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                            model: f.model, registry: chat.registry, base: base)
        let normal = try session.plan(.reply, model: f.model)
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        try #require(!budget.accommodates(normal.input))
        // A local template may require further trims after either first fit.
        func fit(_ input: ContextPlan) throws -> ContextPlan {
            var plan = input
            while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
            return plan
        }
        let compact = try fit(session.plan(.reply, model: small))
        let retry = try fit(normal)
        #expect(budget.accommodates(compact.input) && budget.accommodates(retry.input))

        for (stage, plan) in [("normal", normal), ("4096", compact), ("refit", retry)] {
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            #expect(plan.trace.calls == 1 && plan.verifiedIDs == ids && plan.dependencies.lookup.isEmpty)
            #expect(plan.trace.restricted && plan.trace.localHistory == nil)
            #expect(!plan.dependencies.mandatory.contains(.workspace(unselected)))
            #expect(plan.input.applicationInstructions.contains("Quoting a proposal does not adopt it."))
            #expect(plan.input.applicationInstructions.contains("An assistant reply alone cannot establish a user decision"))
            let refs = plan.trace.sources.filter { $0.kind == .reference }
            let blocks = plan.input.blocks.filter { $0.kind == .reference }
            try #require(refs.compactMap(\.location.workspaceSource) == picks, "\(stage) \(request)")
            try #require(blocks.map(\.citation) == refs.map(\.id) && blocks.count == entries.count)
            for (index, entry) in entries.enumerated() {
                let source = picks[index], block = blocks[index]
                let assistant = entry.key == .suggestion
                #expect(plan.dependencies.mandatory.contains(.workspace(source)))
                #expect(source.id == entry.id && source.version > 0)
                #expect(source.position == (assistant ? "assistant" : "user"))
                let author = assistant ? "Assistant reply" : "User message"
                #expect(block.label == "\(author) · original order \(index + 1)/\(entries.count) · full text · read-only")
                #expect(refs[index].label == block.label)
                #expect(block.text.utf8.elementsEqual(entry.text.utf8))
            }
            for message in plan.input.history {
                guard let entry = entries.first(where: { $0.id == message.sourceMessageID }) else { continue }
                #expect(message.role == (entry.key == .suggestion ? .assistant : .user))
                #expect(message.text.utf8.elementsEqual(entry.text.utf8))
            }
            if request == .current || request == .quoteAssistant {
                #expect(!plan.trace.sources.contains { $0.label.contains("adoption") })
            }
            for entry in entries where entry.key != .suggestion {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(entry.id, true)), device: f.owner)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
        }

        try await chat.complete(claim, retry, answer: "OK.")
        let saved = await chat.service.store.snapshot()
        let trace = try gateway.trace(claim.run.id, device: f.peer, in: saved)
        let refs = trace.sources.filter { $0.kind == .reference }
        try #require(refs.compactMap(\.location.workspaceSource) == picks)
        for (ref, entry) in zip(refs, entries) {
            guard case let .workspace(source, original) = try gateway.resolveCitation(claim.run.id, key: ref.id,
                                                                                    device: f.peer, in: saved) else {
                Issue.record("Expected a reopenable original for \(entry.key)")
                continue
            }
            let text = try await gateway.readWorkspace(source, caller: .page(device: f.peer, draft: original), in: saved)
            #expect(source.id == entry.id && text.utf8.elementsEqual(entry.text.utf8))
            // Excluding a user turn invalidates the paired assistant reply too.
            var revoked = saved
            let origin = entry.key == .suggestion ? second.claim.origin : entry.id
            try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(origin, true)), device: f.owner)
            #expect(throws: (any Error).self) { try revoked.citation(claim.run.id, key: ref.id) }
        }
    }
}
