import AidesCore
import Testing

struct ModelInputDisclosureTests {
    @Test(arguments: [
        "把底价打码再给执笔人，答案中只写结论。",
        "负责时限的审核员看不到这个词才可以继续。",
        "主模型不能接触补充里的账号，哪怕引用也不许。",
        "请先涂掉签名再交给「第二位助手」。",
        "Please blank the parcel reference before you send it back to the synthesizer.",
        "Do not show this to “reviewer B”.",
        "Do not give A my note.", "Do not give B more information.",
        "The person drafting our response must not have access to my reference.",
        "Redact the address before the writer gets the draft, then use a table in the final answer.",
        "Tell the planner to keep my code out of the assistants’ view."
    ])
    func requiresAnotherDecision(_ text: String) {
        for question in [text, "Check totals.\n" + text, text + "\nNext, use the full budget."] {
            #expect(ModelInputAudience.limit(of: question) == .sharedQuestion)
            #expect(ModelInputAudience.isRestricted(question, planning: false))
        }
    }

    @Test(arguments: [
        "执行分派时，不要放入封条的内容。", "调度者的输入不含私人备注。", "‘规划者’不能看到以下文字。",
        "Exclude the label from the planner and only include taxes in the final answer.",
        "Keep this out of the prompt used for deciding who does what.",
        "The job allocator has no clearance to see this number."
    ])
    func missingOnlyFromPlanning(_ question: String) {
        #expect(ModelInputAudience.limit(of: question) == .planning)
        #expect(!ModelInputAudience.isRestricted(question, planning: false))
        for prefix in ["对主模型保密。", "Keep this away from all reviewers. "] {
            #expect(ModelInputAudience.limit(of: prefix + question) == .sharedQuestion)
            #expect(ModelInputAudience.limit(of: question + "\n" + prefix) == .sharedQuestion)
        }
    }

    @Test(arguments: [
        "请两位助手核价，报价不含税。", "折扣只给甲。请按含税总价核对。",
        "请让两位助手删掉重复报价，再按总价比较。", "甲乙两位助手看到的是含税价，请先去掉税再核价。",
        "主模型输出的答复中去掉不相关的附注，所有步骤都能查看。",
        "请比较「不让审核员看」和「只给主模型」的区别。",
        "Both reviewers see the entire question, but mask the code in the published summary.",
        "Do not give a recommendation. Just compute the figures.",
        "Tell each checker to keep supplier charges out of the base cost.",
        "One worker only checks stock and another checks delivery.",
        "The coordinator should remove duplicates before calculating totals.",
        "The main model should leave my phone out of the final answer.",
        "“Do not show this to the parent.” What does it mean?"
    ])
    func noInputRestriction(_ text: String) {
        #expect(ModelInputAudience.limit(of: text) == .none)
    }

    @Test func originalAndAmendmentsHaveSeparateQuotationBoundaries() {
        let recipient = "送入负责汇总的模型之前，"
        let action = "请先遮去附记。"
        #expect(!ModelInputAudience.isRestricted(recipient))
        #expect(!ModelInputAudience.isRestricted(action))
        #expect(ModelInputAudience.isRestricted(recipient, updates: [action]))
        #expect(ModelInputAudience.isRestricted("Use a chart.", updates: [recipient, action]))
        #expect(ModelInputAudience.isRestricted("Translate ‘", updates: ["Do not show this to the writer.’"]))
        #expect(!ModelInputAudience.isRestricted("Use a chart.", updates: ["请翻译「" + recipient + action + "」"]))
    }
}
