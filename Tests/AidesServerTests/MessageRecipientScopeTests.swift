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
        "Compare both and omit the tracking number from the final model’s answer to me."
    ]

    @Test(arguments: examples)
    func removingAnOutputFieldDoesNotRestrictTheModelInput(_ text: String) throws {
        #expect(!TurnOmission.needsCloudRangeReview(text, prior: []))
        #expect(TurnOmission.cloudIssue(text, prior: [], audience: .ordinary) == nil)
        var draft = ComparisonDraft(question: text, originals: ["Price A 310", "Price B 330"], mode: .inline)
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        #expect(delivery.permitsInline(delivery.question(for: .answer), local: false))
    }

    @Test func aSoloRequestStillDeclinesDelegation() {
        let text = "请单独核对两份资料。请在展示给我的清单中省略 C324。"
        #expect(!TurnOmission.needsCloudRangeReview(text, prior: []))
        #expect(TurnOmission.cloudIssue(text, prior: [], audience: .ordinary) == nil)
        var draft = ComparisonDraft(question: text, originals: ["Price A 310", "Price B 330"], mode: .inline)
        draft.shareAll()
        #expect(draft.block == .delegation && draft.delivery == nil)
    }

    @Test func anIndependentInputVetoSurvivesAnOutputInstruction() {
        let zh = "最后答复我的模型，请在输出给我的表格里去掉 C324 这一项"
        let en = "Leave the price code out of the final model's output to me"
        for text in [
            zh + "，不要把谈价格的那段发给模型。", "不要把那段传给模型，" + zh,
            "请从发给云模型的输入中去掉第二段。", "Leave the price code out of the final model's input.",
            en + ", but keep the earlier estimate off the provider.",
            "Do not send the earlier notes to the model. " + en,
            "Do not let the planner see this note. " + en
        ] {
            #expect(TurnOmission.cloudIssue(text, prior: [], audience: .ordinary) != nil)
        }
    }

    @Test func omittingHistoryNeverWaivesAnotherRecipientRestriction() {
        let prior = [Message("Red", role: .user), Message("Noted.", role: .assistant)][...]
        let omit = "Do not send turn 1 to the model."
        #expect(TurnOmission.cloudIssue(omit + " What time?", prior: prior, audience: .directAnswer) == nil)
        let field = "Keep forecast costs out of the input to the cloud provider. Explain the timing."
        #expect(TurnOmission.cloudIssue(field, prior: prior, messageOnly: true, audience: .directAnswer) != nil)
        #expect(TurnOmission.cloudIssue(field, prior: prior, messageOnly: true, audience: .ordinary, reviewedMessageOnly: true) != nil)
        #expect(TurnOmission.cloudIssue(field, prior: prior, messageOnly: true, audience: .directAnswer, reviewedMessageOnly: true) == nil)
        for text in [omit + " Red", omit + " Hide this from the main model.",
                     "Do not send turn 1 to the main model. Compare both.",
                     "Keep this text out of the input to the cloud provider. Explain the timing.",
                     "Keep “data” out of the input to the cloud provider. Explain the timing."] {
            #expect(TurnOmission.cloudIssue(text, prior: prior, messageOnly: true, audience: .directAnswer, reviewedMessageOnly: true) != nil)
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: [false, true])
    func aMissingConfirmationIsDifferentFromARejectedDelivery(_ api: Bool) async throws {
        let route: SubagentFixture.Route = api ? .openai : .subscription
        // No historical replay flag. Neither rejection may create a run,
        // append the question to history or dispatch even a planning frame.
        await #expect(throws: SubagentFixture.AdmissionFailure.sharedInputRequired) {
            try await SubagentFixture.observe("List possible review steps.", grants: "none", solo: false,
                clock: .init(), billing: route, shareInput: false) { _, _ in
                Issue.record("A request without a review reached a receiver")
                return .text("")
            }
        }
        var draft = ComparisonDraft(question: "Compare these offers. Keep the earlier address discussion off the cloud.",
                                    originals: ["A costs 21.", "B costs 15."], mode: .inline)
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        let question = delivery.question(for: .answer)
        try #require(delivery.isValid(question: question, originals: delivery.originals, mode: .inline))
        // The scoped delivery gate runs before ordinary history selection.
        #expect(!delivery.permitsInline(question, local: false))
        #expect(TurnOmission.cloudIssue(question, prior: []) == TurnOmission.cloudRangeNotice)
        await #expect(throws: SubagentFixture.AdmissionFailure.notAdmitted) {
            try await SubagentFixture.observe(question, grants: "none", solo: false,
                clock: .init(), billing: route, verifyRefusal: TurnOmission.audienceNotice,
                delivery: delivery) { _, _ in
                Issue.record("A valid assignment overrode an input veto")
                return .text("")
            }
        }
    }
}
#endif
