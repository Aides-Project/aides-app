import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Compare evidence after it has left recent dialogue. A clickable source
/// alone does not establish what survived in the actual model input.
struct RolledOriginalTests {
    private func roll(_ chat: ContinuityConversation, asking question: String,
                      picking: [UUID] = [], queries: [String] = []) async throws
            -> (ClaimedReply, [(String, ContextPlan)]) {
        for n in 1...6 {
            try await chat.reply("Notebook page \(n)", answer: String(repeating: "Slate and sand. ", count: 340))
        }
        let f = chat.fixture
        try #require(picking.isEmpty != queries.isEmpty)
        var selection: TurnSelection
        if picking.isEmpty {
            let ordinary = try await chat.reply(question, peer: true, answer: "Please select a source.")
            #expect(ordinary.plan.trace.sources.isEmpty && ordinary.plan.verifiedIDs.isEmpty)
            selection = TurnSelection(revision: await chat.service.store.snapshot().contextRevision ?? 0)
            selection.modelID = f.model.id
            selection.lookup = true
        } else {
            selection = try await chat.revisionSelection(question, picking: picking)
        }
        let claim = try await chat.submit(question, peer: true, selection: selection)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                            model: f.model, registry: chat.registry, base: base)
        if !queries.isEmpty {
            let before = try session.plan(.reply, model: f.model)
            #expect(before.trace.sources.isEmpty && before.verifiedIDs.isEmpty)
            let menu = try session.plan(.lookup, model: f.model)
            #expect(try menu.input.reviewableText().contains("search_history"))
            let actions = queries.map { ["op": "search_history", "query": $0] }
            let batch = try JSONEncoder().encode(["requests": actions])
            let result = try await session.evaluate(String(decoding: batch, as: UTF8.self), latest: fixedState(state))
            try #require(result.gained)
        }
        func fit(_ draft: ContextPlan, to model: ModelProfile) throws -> ContextPlan {
            let budget = ContextBudget(model: model, purpose: .reply)
            var plan = draft
            while !budget.accommodates(plan.input) { try #require(try plan.trimOptional()) }
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
            #expect(plan.trace.calls == (queries.isEmpty ? 1 : 2))
            #expect(plan.trace.estimatedBytes == (try plan.input.inputBytes()))
            #expect(plan.trace.restricted && plan.input.history.count.isMultiple(of: 2))
            return plan
        }
        var wide = f.model, small = f.model
        wide.contextLength = 32_768
        small.contextLength = 16_384
        let normal = try fit(session.plan(.reply, model: wide), to: wide)
        let compact = try fit(session.plan(.reply, model: small), to: small)
        let retry = try fit(normal, to: small)
        // Selected sources are required even on a template retry. Optional
        // search excerpts can be trimmed, but cannot leave phantom citations.
        small.contextLength = 4096
        let narrow = try fit(normal, to: small)
        let kept = narrow.trace.sources.map(\.id)
        let sent = narrow.input.blocks.filter { $0.kind != .progress }
        #expect(kept == sent.map(\.citation))
        #expect(sent.allSatisfy { normal.input.blocks.contains($0) })
        var variants = [("32K", normal), ("16K", compact), ("refit", retry)]
        if queries.isEmpty || kept.count == normal.trace.sources.count {
            variants.append(("4096", narrow))
        } else {
            #expect(narrow.trace.omissions.contains("Optional context trimmed to fit."))
        }
        return (claim, variants)
    }

    @Test(arguments: [8, 100])
    func identifierAndScopeAreAtOppositeEndsOfOneLine(_ repeats: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let header = "展台样签 MY46 原拟用孔雀蓝"
        let restriction = "整条只作废稿禁止使用"
        let source = header + String(repeating: "按展柜编号顺序排版", count: repeats) + restriction
        if repeats == 100 { try #require(source.count > 700) }
        let seed = try await chat.reply(source, answer: "收到。")
        let (claim, variants) = try await roll(chat, asking: "展台样签 MY46 的配色能直接采用吗？", queries: ["MY46"])
        for (stage, plan) in variants {
            #expect(!plan.input.history.contains { $0.sourceMessageID == seed.claim.origin })
            #expect(plan.verifiedIDs == [seed.claim.origin])
            let item = try #require(plan.trace.sources.first { $0.location.id == seed.claim.origin && $0.label.contains("user") })
            let delivered = plan.input.blocks.filter { $0.kind == .history && $0.citation == item.id }
            let intact = delivered.contains { $0.text.contains(header) && $0.text.contains(restriction) }
            // A generic excerpt label or ellipsis does not say a qualifying
            // part of this source is missing. Require a host-visible gap.
            let gap = plan.trace.omissions.contains { !$0.isEmpty && plan.input.applicationInstructions.contains($0) }
            #expect(intact || (repeats == 100 && gap), "\(stage) omitted the closing restriction without a gap")
        }
        let retry = try #require(variants.last?.1)
        if let item = retry.trace.sources.first(where: { $0.location.id == seed.claim.origin }) {
            try await chat.complete(claim, retry, answer: "待核对。")
            let saved = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
            guard case let .text(reopened) = try saved.citation(claim.run.id, key: item.id) else {
                Issue.record("Expected the original message")
                return
            }
            #expect(reopened == source)
            var revoked = saved
            try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(seed.claim.origin, true)), device: f.peer)
            #expect(throws: (any Error).self) { try revoked.citation(claim.run.id, key: item.id) }
        }
    }

    @Test func theClosingSpanStaysInTheMatchedSentenceWhenReopened() throws {
        let key = "Draft ZH-504 "
        let closing = " only valid until the first rehearsal"
        let text = key + String(repeating: "padded seat ", count: 420) + closing + "\nUnrelated record XR93"
        let original = Message(text, role: .user)
        let hit = HistoryExcerpt(original, version: 4, query: HistoryQuery("ZH-504"))
        let reloaded = try #require(HistoryExcerpt(restoring: original, version: 4, at: hit.location))
        #expect(reloaded.text == hit.text && hit.text.count <= 350 && hit.preview.contains("ZH-504"))
        let expanded = reloaded.expanded()
        #expect(expanded.text.count <= 4000)
        for excerpt in [hit, expanded] {
            #expect(excerpt.text.contains(key) && excerpt.text.contains("\n…\n"))
            #expect(excerpt.text.contains(closing) && !excerpt.text.contains("XR93"))
            #expect(HistoryExcerpt(restoring: original, version: 4, at: excerpt.location)?.text == excerpt.text)
        }
    }

    @Test(arguments: [true, false])
    func twoSuccessiveUndoRequestsHaveSeparateSources(_ separate: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let versions = ["任务：制作纸灯\n灯罩：米色", "灯罩改为朱红色。", "灯罩改为绀青色。"]
        let undos = separate ? ["撤销上次修改。", "撤销上次修改。"] : ["撤销最后两次修改。"]
        var ids = [UUID]()
        for text in versions + undos {
            let sent = try await chat.reply(text, answer: "收到。")
            ids.append(sent.claim.origin)
        }
        let (claim, variants) = try await roll(chat, asking: "继续。现在灯罩应该用什么颜色？", picking: ids)
        let state = await chat.service.store.snapshot()
        for (stage, plan) in variants {
            let evidence = plan.trace.sources.filter { ids.contains($0.location.id) }
            #expect(evidence.map(\.location.id) == ids, "\(stage) lost a distinct user turn")
            let keys = Set(evidence.map(\.id))
            #expect(plan.input.blocks.filter { keys.contains($0.citation) }.map(\.text) == versions + undos, "\(stage)")
            // The host attests the original order, never guesses the current version.
            #expect(plan.verifiedIDs == Set(ids))
            #expect(evidence.allSatisfy { $0.kind == .reference && $0.location.workspaceSource?.messageAuthor == .user })
            #expect(!evidence.contains { $0.label.contains("requested version") })
            #expect(keys.count == versions.count + undos.count)
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            for id in ids.suffix(undos.count) where evidence.contains(where: { $0.location.id == id }) {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(id, true)), device: f.owner)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
            }
        }
    }

    @Test(arguments: [true, false])
    func anUnavailableUndoCannotCompleteTheRollback(_ attachment: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        for step in ["Task: Weave a quilt\nBacking: indigo", "Update the backing to ivory.",
                     "Update the backing to grey."] {
            try await chat.reply(step, answer: "OK.")
        }
        let first = try await chat.reply("Undo the last change.",
            file: attachment ? .init(name: "sample.txt", text: "Private note UG46") : nil,
            answer: "Private acknowledgment PJ92")
        let remaining = try await chat.reply("撤销上次修改。", answer: "OK.")
        let excluded = first.claim.origin
        if !attachment {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .exclude(excluded, true)), device: f.owner)
            }
        }
        let (_, variants) = try await roll(chat, asking: "Continue. What is the current backing?",
                                            queries: ["Undo the last change.", "撤销上次修改。"])
        for (stage, plan) in variants {
            #expect(plan.verifiedIDs == [remaining.claim.origin])
            #expect(plan.trace.sources.map(\.location.id) == [remaining.claim.origin])
            #expect(!plan.trace.sources.contains { $0.location.id == excluded || $0.label.contains("requested version") },
                    "\(stage) linked across a missing decision")
            let text = try plan.input.reviewableText()
            #expect(!text.contains("UG46") && !text.contains("PJ92") && !text.contains("Undo the last change."))
        }
    }
}
