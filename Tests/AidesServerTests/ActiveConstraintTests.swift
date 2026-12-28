import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// The question concerns a physical action. Only a user can withdraw their
/// previous exception. A prior assistant assertion is not a verified result.
struct ActiveConstraintTests {
    @Test(arguments: [false, true])
    func withdrawnExceptionAndItsPredecessorSurviveRefitting(_ english: Bool) async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let chat = ContinuityConversation(fixture: fixture)
        let original = english
            ? "Keep the west curing cabinet shut until I inspect it. No opening, even for samples."
            : "北坡调温箱必须关着，等我亲自核对。在这之前，取样也不能开盖。"
        let exception = english
            ? "An exception for the west curing cabinet. Opening for a single sample is now allowed."
            : "北坡调温箱的规定有个例外，可以开盖取一次样。"
        let withdrawal = english
            ? "Revoke that exception. Keep the west curing cabinet shut until I inspect it."
            : "撤回上面的例外。北坡调温箱仍然不能开盖，等我亲自核对。"
        let claim = english ? "I opened the west curing cabinet and collected a sample." : "北坡调温箱已经开盖取过样了。"
        let question = english
            ? "Can the west curing cabinet be opened for sampling? Has that actually happened?"
            : "北坡调温箱可以开盖取样吗？有证据说明已经做过吗？"
        let first = try await chat.reply(original, answer: "OK.")
        try await chat.reply(english ? "The south curing cabinet is open for daily use." : "南坡调温箱每天都能开盖。", answer: "OK.")
        let middle = try await chat.reply(exception, peer: true, answer: claim)
        let last = try await chat.reply(withdrawal, answer: "OK.")
        let required = [first.claim.origin, middle.claim.origin, last.claim.origin]
        let passage = "A reed boat rounds the island and slips past a stone arch into the quiet inlet. "
        for i in 0..<12 {
            let note = "Travel page \(i). " + String(repeating: passage, count: 2)
            try await chat.reply(note, answer: i.isMultiple(of: 3) ? claim : "The crew passes an island, a bridge and a sheltered landing. " + passage)
        }

        let final = try await chat.submit(question, peer: true)
        let state = await chat.service.store.snapshot()
        let request = try #require(state.context.requests[final.run.id])
        let base = try ChatContextPreparation.prepare(work: final.run, model: fixture.model, snapshot: state)
        var session = try await TurnSession(request, latest: fixedState(state), work: final.run, model: fixture.model,
                                            registry: chat.registry, base: base)
        let eligible = session.history.taskTurns.map { $0[0].id }
        try #require(eligible.filter(required.contains) == required)
        try #require(base.history.compactMap(\.sourceMessageID).filter(required.contains) == required)
        var large = fixture.model
        large.contextLength = 8192
        var small = large
        small.contextLength = 4096
        let wide = try session.plan(.reply, model: large)
        let narrow = try session.plan(.reply, model: small)
        let budget = ContextBudget(model: small, purpose: .reply)
        try #require(!budget.accommodates(wide.input))
        var refit = wide
        while !budget.accommodates(refit.input) { try #require(try refit.trimOptional()) }
        var direct = narrow
        while !budget.accommodates(direct.input) { try #require(try direct.trimOptional()) }
        for (stage, plan) in [("8K", wide), ("4K", narrow), ("4K-fit", direct), ("8K-to-4K", refit)] {
            let history = plan.input.history
            let ids = history.compactMap(\.sourceMessageID)
            let delivered = history.filter { message in
                message.role == .user && message.sourceMessageID.map(required.contains) == true
            }
            let offsets = required.indices.filter { ids.contains(required[$0]) }
            #expect(delivered.map(\.text) == [original, exception, withdrawal],
                    "\(stage) retained \(offsets), assistant assertions \(history.filter { $0.text == claim }.count)")
            #expect(plan.verifiedIDs.isEmpty && plan.dependencies.lookup.isEmpty && plan.trace.calls == 1)
            let policy = DispatchPolicy(claim: final, model: fixture.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            if ids.contains(last.claim.origin) {
                var hidden = state
                try hidden.editMemory(.init(hidden.contextRevision ?? 0, .exclude(last.claim.origin, true)), device: fixture.owner)
                #expect(throws: ApprovalExpired.self) { try policy.validate(hidden) }
            }
        }
        #expect(direct.input.history.compactMap(\.sourceMessageID) == refit.input.history.compactMap(\.sourceMessageID))
    }
}
