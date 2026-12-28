import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct DerivedTrialHistoryTests {
    enum Probe: CaseIterable { case near, distant, distantRequest }

    /// The menu, the user's own subsequent trial, and the assistant's
    /// speculation are three different sources. Only the user reports a result.
    @Test(arguments: Probe.allCases)
    func laterTrialOutsideBothHistoryWindows(_ probe: Probe) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("南坡栈道的夜跑灯原想用头灯，你能再提两款备选吗？",
                                         answer: "可以试试挂灯或腰灯。")
        func background(_ range: Range<Int>) async throws {
            for i in range {
                let line = "细雨沿着屋檐落下，院子里传来麻雀的叫声。"
                try await chat.reply("雨景散文练习 \(i)", answer: String(repeating: line, count: 80))
            }
        }
        try await background(0..<6)
        let user = "南坡栈道的夜跑灯我改用夹灯，刚亲自复试过，只亮了半分钟就灭了。"
        let guess = "我猜是电池触点松动"
        let response = guess + "。" + String(repeating: "下次可以换一组新电池做对照。", count: 12)
        try #require(response.utf8.count > 384)
        let change = try await chat.reply(user, answer: response)
        let id = change.claim.origin
        try #require(change.plan.trace.localHistory?[first.claim.run.id] != nil)
        try await background(6..<(probe == .near ? 12 : 31))

        // Pausing automatic memory creation does not hide ordinary same-chat
        // originals. Explicitly excluding a message below does.
        if probe == .distantRequest {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .automatic(.chat(f.chat.id), false)), device: f.owner)
            }
        }
        let ask = probe == .distantRequest ? "请简述南坡栈道的夜跑灯最终选型和复试结果。"
                                           : "南坡栈道的夜跑灯最终选了哪款，复试结果怎么样？"
        let claim = try await chat.submit(ask, peer: true)
        let state = await f.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        if probe == .distantRequest { #expect(!state.automaticAllowed(for: pin)) }
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
                                            model: f.model, registry: chat.registry, base: base)
        let history = session.history
        try #require(!session.needsLookup && history.localPairs[id]?.derived == true)
        try #require(history.order[id] != nil && !history.recent.contains { $0.id == id })
        try #require(!history.earlier.contains { $0.id == id })
        try #require(history.taskTurns.contains { $0.first?.id == id })
        #expect(!history.search(id.uuidString).contains { $0.id == id })
        #expect(history.planningRevision(id) == nil)
        if probe != .near {
            let candidates = history.revisionOriginals.map { history.order[$0.id] }
            #expect(history.revisionOriginals.contains { $0.id == id }, "candidate positions \(candidates)")
            #expect(session.revisions.contains { $0.id == id }, "revision hit missing at 7, scored \(HistoryQuery(ask).score(user))")
        }

        let normal = try session.plan(.reply, model: f.model)
        var small = f.model
        small.contextLength = 4096
        let compact = try session.plan(.reply, model: small)
        let budget = ContextBudget(model: small, purpose: .reply)
        var retry = normal
        while !budget.accommodates(retry.input) { try #require(try retry.trimOptional()) }
        for (stage, plan) in [("normal", normal), ("4096", compact), ("refit", retry)] {
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
            let source = plan.trace.sources.first { $0.kind == .history && $0.location.id == id && $0.label.contains("user") }
            let sent = plan.input.blocks.contains { $0.kind == .history && $0.citation == source?.id && $0.text == user }
            #expect(source != nil && sent, "\(stage) lost the user's trial result")
            #expect(try !plan.input.reviewableText().contains(guess))
            #expect(plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
        }
        try await chat.complete(claim, retry, answer: "收到。")
        if probe == .distant {
            let lookup = try await chat.submit("Recall 南坡栈道的夜跑灯")
            let snapshot = await f.service.store.snapshot()
            let request = try #require(snapshot.context.requests[lookup.run.id])
            let input = try ChatContextPreparation.prepare(work: lookup.run, model: f.model, snapshot: snapshot)
            var planner = try await TurnSession(request, latest: fixedState(snapshot), work: lookup.run,
                                                model: f.model, registry: chat.registry, base: input)
            let plan = try planner.plan(.lookup, model: f.model)
            #expect(try !plan.input.reviewableText().contains("半分钟"))
            let read = #"{"requests":[{"op":"search_history","query":"南坡栈道的夜跑灯"}]}"#
            _ = try await planner.evaluate(read, latest: fixedState(snapshot))
            let reply = try planner.plan(.reply, model: f.model)
            #expect(!reply.dependencies.lookup.isEmpty)
            #expect(try !reply.input.reviewableText().contains("半分钟"))
        } else {
            try await f.service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .exclude(id, true)), device: f.owner)
            }
            let denied = try await chat.reply(ask, peer: true)
            #expect(!denied.plan.trace.sources.contains { $0.location.id == id })
            #expect(try !denied.plan.input.reviewableText().contains("半分钟"))
        }
    }
}
