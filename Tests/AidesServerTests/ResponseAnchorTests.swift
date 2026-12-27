import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ResponseAnchorTests {
    /// The acknowledgement supplies a search hit, never the new value.
    /// Changing the length of unrelated replies moves the same exchange
    /// between the earlier catalog and the recent window.
    @Test(arguments: [false, true], [false, true])
    func keepTheStatementBehindAMatchedReply(_ compact: Bool, _ limitedOverlap: Bool) async throws {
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
        let claim = try await chat.submit(query, peer:true)
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work:claim.run, model:f.model, snapshot:state)
        #expect(base.history.contains { $0.sourceMessageID == change.claim.origin } == compact)
        for window in [f.model.contextLength, 4096] {
            var model = f.model
            model.contextLength = window
            while !ContextBudget(model:model, purpose:.reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let body = try plan.input.reviewableText()
            #expect(body.components(separatedBy:update).count == 2)
            #expect(body.contains(ack))
            if let first = body.range(of:update), let second = body.range(of:ack) {
                #expect(first.upperBound <= second.lowerBound)
            }
            if !compact {
                #expect(plan.input.blocks.contains { $0.kind == .history && $0.text == update && $0.label.contains("user") })
                #expect(plan.input.blocks.contains { $0.kind == .history && $0.text == ack && $0.label.contains("unverified") })
            }
            let policy = DispatchPolicy(claim:claim, model:f.model, plan:plan, registry:chat.registry)
            try policy.validate(state)
            if body.contains(update) {
                var revoked = state
                try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(change.claim.origin, true)), device:f.peer)
                #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
                let again = try ChatContextPreparation.prepare(work:claim.run, model:f.model, snapshot:revoked)
                var session = try await TurnSession(pin, latest:fixedState(revoked), work:claim.run, model:f.model,
                                                    registry:chat.registry, base:again)
                let filtered = try session.plan(.reply, model:f.model).input.reviewableText()
                #expect(!filtered.contains(update) && !filtered.contains(ack))
            }
        }
    }
}
