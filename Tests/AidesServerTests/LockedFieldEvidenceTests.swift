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
        let claim = try await chat.submit(question, peer: true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        let ids = Set(entries.map(\.id))
        let recent = Set(base.history.compactMap(\.sourceMessageID))
        try #require(rolled ? ids.isDisjoint(with: recent) : ids.isSubset(of: recent))
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                            model: f.model, registry: chat.registry, base: base)
        let normal = try session.plan(.reply, model: f.model)
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        let compact = try session.plan(.reply, model: small)
        var retry = normal
        try #require(!budget.accommodates(normal.input))
        while !budget.accommodates(retry.input) { try #require(try retry.trimOptional()) }
        #expect(budget.accommodates(compact.input))

        let required: [Source] = switch request {
        case .current: [.original, .edit]
        case .quoteAssistant: [.suggestion]
        case .adopted, .withdrawn: entries.map(\.key)
        }
        for (stage, plan) in [("normal", normal), ("4096", compact), ("refit", retry)] {
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            #expect(plan.trace.calls == 1 && plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty)
            var delivered = [Source]()
            // Earlier blocks precede native messages. Match by actual source
            // ID and role. An answer echoing a field is not the user's choice.
            for block in plan.input.blocks where block.kind == .history {
                let cite = try #require(plan.trace.sources.first { $0.id == block.citation && $0.kind == .history })
                guard let entry = entries.first(where: { $0.id == cite.location.id }) else { continue }
                #expect(cite.location.version > 0 && cite.label == block.label)
                if entry.key == .suggestion {
                    #expect(block.label.contains("assistant") && block.label.contains("unverified"))
                    #expect(!block.label.contains("adoption") && !block.label.contains("requested version"))
                } else {
                    #expect(block.label.contains("user"))
                }
                if block.text == entry.text { delivered.append(entry.key) }
            }
            for message in plan.input.history {
                guard let entry = entries.first(where: { $0.id == message.sourceMessageID }) else { continue }
                #expect(message.role == (entry.key == .suggestion ? .assistant : .user))
                if message.text == entry.text { delivered.append(entry.key) }
            }
            let observed = delivered.filter(required.contains)
            #expect(observed == required, "\(stage) \(request) english=\(english) rolled=\(rolled), delivered \(delivered)")
            if request == .current || request == .quoteAssistant {
                #expect(!plan.trace.sources.contains { $0.label.contains("adoption") })
            }
            // The user's exclusion of the edit also excludes its assistant reply.
            let origins = Set(entries.filter { delivered.contains($0.key) }.map {
                $0.key == .suggestion ? second.claim.origin : $0.id
            })
            for id in origins {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(id, true)), device: f.owner)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
        }

        if rolled {
            try await chat.complete(claim, retry, answer: "OK.")
            let saved = await chat.service.store.snapshot()
            for source in retry.trace.sources where source.kind == .history {
                guard let entry = entries.first(where: { $0.id == source.location.id }) else { continue }
                guard case let .text(original) = try saved.citation(claim.run.id, key: source.id) else {
                    Issue.record("Expected a reopenable original for \(entry.key)")
                    continue
                }
                #expect(original == entry.text)
            }
        }
    }
}
