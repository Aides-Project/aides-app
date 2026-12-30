import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ResponseAnchorTests {
    enum Origin: CaseIterable { case recent, lookup, selected }

    /// The acknowledgement supplies a search hit, never the new value.
    /// Changing the length of unrelated replies moves the same exchange
    /// between the earlier catalog and the recent window.
    @Test(arguments: Origin.allCases, [false, true])
    func keepTheStatementBehindAMatchedReply(_ origin: Origin, _ limitedOverlap: Bool) async throws {
        let compact = origin == .recent
        let picked = origin == .selected
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("城南夜跑的物资保管人是季凡。", answer: "好的。")
        let update = "The new custodian for the running gear is Noor."
        let ack = limitedOverlap ? "物资交接的联系人已调整。" +
            (compact ? "" : String(repeating:"按你发来的安排执行。", count:14)) : "明白，城南夜跑的物资保管人已更新。"
        let change = try await chat.reply(update, answer: ack)
        let noise = String(repeating: "Waves roll past the jetty. ", count: compact ? 7 : 46)
        for n in 0..<27 { try await chat.reply("朗读练习 \(n)", answer: noise) }

        let query = limitedOverlap ? "夜跑活动结束，我该把物资送去给谁？" : "请给城南夜跑的物资保管人写一句归还提醒，开头称呼对方姓名。"
        let literals = ["running gear", limitedOverlap ? "联系人已调整" : "物资保管人已更新"]
        let ids = [change.claim.origin, change.claim.run.id]
        let before = await chat.service.store.snapshot()
        var selection = TurnSelection(revision: try #require(before.contextRevision))
        selection.modelID = f.model.id
        selection.lookup = origin == .lookup
        if picked {
            let draft = OptionsRequest(f.chat)
            var sources = [WorkspaceSource]()
            for (id, literal) in zip(ids, literals) {
                let search = WorkspaceSearchRequest(workspace: try #require(before.workspaceID),
                                                    draft: draft, query: literal, kind: .message)
                let page = try await OperationGateway(registry: chat.registry).searchWorkspace(
                    search, caller: .page(device: f.peer, draft: draft), in: before)
                sources.append(try #require(page.hits.first { $0.source.id == id }?.source))
            }
            selection.workspaceSources = sources
        }
        let claim = try await chat.submit(query, peer: true, selection: compact ? nil : selection)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run, model:f.model, snapshot:state)
        #expect(base.history.contains { $0.sourceMessageID == change.claim.origin } == compact)
        let automatic = try await chat.plan(claim)
        #expect(automatic.dependencies.lookup.isEmpty)
        #expect(automatic.verifiedIDs == (picked ? Set(ids) : []))
        #expect(!automatic.trace.sources.contains { $0.kind == .history })
        var initial = automatic
        if origin == .lookup {
            let unsearched = try automatic.input.reviewableText()
            #expect(!unsearched.contains(update) && !unsearched.contains(ack))
            var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                                registry: chat.registry, base: base)
            let prompt = try session.plan(.lookup, model: f.model)
            #expect(try prompt.input.reviewableText().contains("search_history"))
            // The two originals are independent hits. The assistant's
            // acknowledgement alone never supplies or authenticates the name.
            let reads = literals.map { ["op": "search_history", "query": $0] }
            let payload = try JSONEncoder().encode(["requests": reads])
            _ = try await session.evaluate(String(decoding: payload, as: UTF8.self), latest: fixedState(state))
            initial = try session.plan(.reply, model: f.model)
            #expect(initial.trace.restricted)
            #expect(initial.verifiedIDs == Set(ids))
            #expect(initial.trace.sources.filter { $0.kind == .history }.map(\.location.id) == ids)
        }
        for window in [32_768, 16_384, 4096] {
            var model = f.model
            model.contextLength = window
            var plan = initial
            let budget = ContextBudget(model: model, purpose: .reply)
            while !budget.accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let body = try plan.input.reviewableText()
            let hits = plan.trace.sources.filter { $0.kind == .history }
            let blocks = plan.input.blocks.filter { $0.kind == .history }
            #expect(hits.map(\.id) == blocks.map(\.citation))
            if compact {
                let rows = plan.input.history.filter {
                    $0.sourceMessageID == change.claim.origin || $0.sourceMessageID == change.claim.run.id
                }
                #expect(rows.isEmpty || rows.map(\.text) == [update, ack])
                #expect(rows.isEmpty || (rows.first?.role == .user && rows.last?.role == .assistant))
                #expect(hits.isEmpty && rows.isEmpty == !body.contains(update))
                #expect(body.contains(ack) == body.contains(update))
            } else if picked {
                let references = plan.trace.sources.filter { $0.kind == .reference }
                #expect(hits.isEmpty && references.compactMap(\.location.workspaceSource) == (selection.workspaceSources ?? []))
                #expect(references.first?.label.hasPrefix("User message") == true)
                #expect(references.last?.label.hasPrefix("Assistant reply") == true)
                #expect(plan.input.blocks.filter { $0.kind == .reference }.map(\.text) == [update, ack])
            } else {
                let kept = hits.map(\.location.id)
                #expect(kept == ids.filter(kept.contains))
                #expect(kept.contains(change.claim.origin) == body.contains(update))
                #expect(kept.contains(change.claim.run.id) == body.contains(ack))
                for (hit, block) in zip(hits, blocks) {
                    let user = hit.location.id == change.claim.origin
                    #expect(block.label.contains(user ? "user" : "unverified"))
                    #expect(block.text == (user ? update : ack))
                }
            }
            // A second template fit can discard the optional acknowledgement
            // before recent pairs. A signed selection must retain both originals.
            if window >= 16_384 { #expect(body.contains(update)) }
            if picked || window == 32_768 || (body.contains(update) && body.contains(ack)) {
                #expect(body.components(separatedBy:update).count == 2)
                let first = try #require(body.range(of: update))
                let second = try #require(body.range(of: ack))
                #expect(first.upperBound <= second.lowerBound)
            } else if compact {
                #expect(plan.input.history.count < initial.input.history.count)
                #expect(!plan.input.history.contains { $0.sourceMessageID == change.claim.origin })
            } else {
                #expect(!budget.accommodates(initial.input))
                #expect(!body.contains(ack))
                #expect(plan.trace.omissions.contains("Optional context trimmed to fit."))
            }
            let policy = DispatchPolicy(claim:claim, model:f.model, plan:plan, registry:chat.registry)
            try policy.validate(state)
            if body.contains(update) || body.contains(ack) {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(change.claim.origin, true)), device:f.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
                if picked {
                    let denied = revoked
                    await #expect(throws: (any Error).self) {
                        let retry = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: denied)
                        _ = try await TurnSession(pin, latest: fixedState(denied), work: claim.run, model: f.model,
                                                  registry: chat.registry, base: retry)
                    }
                    continue
                }
                let again = try ChatContextPreparation.prepare(work:claim.run, model:f.model, snapshot:revoked)
                var session = try await TurnSession(pin, latest:fixedState(revoked), work:claim.run, model:f.model,
                                                    registry:chat.registry, base:again)
                let filtered = try session.plan(.reply, model:f.model).input.reviewableText()
                #expect(!filtered.contains(update) && !filtered.contains(ack))
            }
        }
    }
}
