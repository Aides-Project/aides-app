import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct HomeSubagentDeclineTests {
    @Test func textCannotSupplyAComparisonGrant() {
        for text in ["Never delegate.", "Ask another agent for help.", "分别核对两份说明。", "请翻译「不要分工」。"] {
            #expect(HomeResearchReader.accepts(text))
        }
        #expect(HomeLegacyComparison.permits(nil, delivery: nil))
        #expect(!HomeLegacyComparison.permits(.v2, delivery: nil))
        #expect(!HomeLegacyComparison.permits(.v1, delivery: nil))
    }

    @Test func contentAndLengthLimitsApplyBeforeAReview() {
        #expect(!HomeResearchReader.accepts("  \n"))
        #expect(!HomeResearchReader.accepts(String(repeating: "中", count: 1_366)))
        #expect(HomeResearchReader.accepts(String(repeating: "中", count: 1_365)))
        #expect(!HomeResearchReader.accepts("Authorization: Bearer abcdefgh0123456789abcdefghijkl"))
    }
}

extension HomeSubagentDeclineTests {
    private func verifyRecipients(_ text: String) throws {
        var draft = ComparisonDraft(question: text, originals: ["North source", "South source"], mode: .home)
        #expect(draft.delivery == nil)
        draft.choices = draft.slots.map { _ in .main }
        let review = try #require(draft.delivery)
        #expect(review.conditions.map(\.text) == draft.slots)
        for part in draft.slots {
            for role in [ComparisonDelivery.Role.planning, .first, .second] {
                #expect(!review.question(for: role).contains(part))
            }
            #expect(review.question(for: .answer).contains(part))
        }
        #expect(!review.isValid(question: text + "!", originals: draft.originals, mode: .home))
    }

    @Test func modelInstructionsStayWithTheirReviewedRecipients() throws {
        for text in [
            "Please don’t call any other agents. Which supplier should I pick?",
            "Avoid involving assistants in this comparison.",
            "Do not involve other assistants or helpers.",
            "I'd prefer to work alone.", "Please answer on your own.",
            "No sub-agents.", "Don’t use any additional helpers.",
            "No need to delegate this.", "I do not want any helpers.",
            "Check Tasks and Notes yourself for the exact title 'Pine'.",
            "Never delegate.", "Don't use sub-agents.", "Do it yourself",
            "请不要把这份材料分工处理。", "不用子代理", "请勿启动助手。",
            "别让其他助手参与这次比较。", "你自己回答。", "只要你一个人处理。", "不允许再开子任务。",
            "不要向助手发送资料。", "Do not share either quote with another agent.",
            "分别核价，但不要分工。", "先不要让助手下单，也不要委派核价。",
            "Don't let agents submit anything and don't involve other agents.",
            "The note says ‘don’t delay’. Please don’t call any agents.",
            "「请两位助手核对」是原文。不要启动助手。"
        ] {
            try verifyRecipients(text)
        }
    }

    @Test func ambiguousHelpAndAdditionalWork() throws {
        try verifyRecipients("别再找人帮忙，直接比较一下这两份报价。")
        try verifyRecipients("请独立完成。")
        try verifyRecipients("No need to delegate anything else.")
        try verifyRecipients("Have two assistants check. Do not delegate the review.")
        try verifyRecipients("Compare the words ‘别再找人帮忙’ and ‘无需帮助’.")
    }

    @Test func quotedOrdersAndActionRestrictionsAreNotDelegationDecisions() throws {
        for text in [
            "Please delegate each quote to a different assistant. Do not delegate any buying decisions.",
            "Have two assistants work independently. No need to delegate anything else.",
            "请让两位助手独立完成核价，不要下单。",
            "分别让两位助手核价，不要下单。",
            "先让两位助手分别计算各自总价。不要让助手下单。",
            "请分别启动两位助手。不要让助手代表我发邮件。",
            "请两位助手分别比较，但禁止委托助手直接付款。",
            "分别计算，不要修改记录。", "Do not send messages. Read both lists.",
            "Use two agents. Do not ask assistants to place orders.",
            "Ask two helpers to check prices. No assistants may place orders.",
            "Do not let the agents edit the order.",
            "Quote A says ‘don’t call other agents’. Please compare both quotes.",
            "Compare “No helpers” and ‘Never delegate’.", "Compare 'don’t use assistants' with 'other'.",
            "请比较「不要调用其他助手」和“不要分工”。", "Translate \u{60}Never delegate\u{60}.",
            "> Please don't ask the assistants.\nCompare the figures only."
        ] {
            try verifyRecipients(text)
        }
    }
}
