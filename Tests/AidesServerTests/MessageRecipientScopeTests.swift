#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct MessageRecipientScopeTests {
    static let examples = [
        "请分开核对两份报价的金额和到货时间，再比较。最后答复我的模型，请在输出给我的表格里去掉 H613 这一项，其他步骤照常。",
        "Compare the two offers. Check the amounts and delivery dates separately. Leave H613 out of the final model's output to me, even if it used the code in its calculations.",
        "请核对两份资料。请在展示给我的清单中省略 C324。",
        "Compare both and omit the tracking number from the final model’s answer to me.",
        "请单独核对两份资料。不要把那段传给模型。",
        "Do not let the planner see this note. Leave the price code out of the final model's output to me.",
        "Do not send turn 1 to the main model. Compare both."
    ]

    @Test(arguments: examples, ComparisonDelivery.Audience.allCases)
    func onlyReviewedRecipientsReceiveEachCondition(_ text: String, _ audience: ComparisonDelivery.Audience) throws {
        let originals = ["Price A 310", "Price B 330"]
        var draft = ComparisonDraft(question: text, originals: originals, mode: .inline)
        try #require(!draft.slots.isEmpty && draft.delivery == nil)
        draft.choices = Array(repeating: audience, count: draft.slots.count)
        let delivery = try #require(draft.delivery)
        let answer = delivery.question(for: .answer)
        #expect(delivery.permitsInline(answer, local: false))
        #expect(!delivery.permitsInline(answer + " changed", local: false))
        #expect(!delivery.isValid(question: answer, originals: Array(originals.reversed()), mode: .inline))
        for slot in draft.slots {
            #expect(!delivery.question(for: .planning).contains(slot))
            #expect(delivery.question(for: .first).contains(slot) == (audience == .firstAndMain || audience == .checksAndMain))
            #expect(delivery.question(for: .second).contains(slot) == (audience == .secondAndMain || audience == .checksAndMain))
            #expect(answer.contains(slot) == (audience != .withheld))
        }
        #expect(!delivery.question(for: .first).contains(originals[1]))
        #expect(!delivery.question(for: .second).contains(originals[0]))
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [SubagentFixture.Route.openai, .subscription])
    func approvalMustCoverTheActualPair(_ route: SubagentFixture.Route) async throws {
        // observe checks that refusal created no task, history entry or call.
        await #expect(throws: SubagentFixture.AdmissionFailure.sharedInputRequired) {
            try await SubagentFixture.observe("List possible review steps.", grants: "none", solo: false,
                clock: .init(), billing: route, shareInput: false) { _, _ in
                Issue.record("A request without a review reached a receiver")
                return .text("")
            }
        }
        let text = "Compare these offers. Keep the earlier address discussion off the cloud."
        let pair = text + "\nI1: A costs 21.\nI2: B costs 15."
        await #expect(throws: SubagentFixture.AdmissionFailure.scopedInputRequired) {
            try await SubagentFixture.observe(pair, grants: "none", solo: false, clock: .init(), billing: route) { _, _ in
                Issue.record("A single shared grant covered two separately declared originals")
                return .text("")
            }
        }
        var draft = try #require(ComparisonDraft.inline(pair))
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        let question = delivery.question(for: .answer)
        try await RealComponentFixture.isolated(syntheticSubscription: route == .subscription,
                                                 syntheticResponses: route == .openai) { f in
            let (claim, _, _) = try await SubagentFixture.submit(question, fixture: f, grants: "none",
                                                                billing: route, delivery: delivery)
            let state = await f.service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            #expect(pin.selection?.delivery == delivery && pin.permitsSubagents)
            #expect(pin.basis?.isolated == true && state.context.calls.isEmpty)
        }
    }
}
#endif
