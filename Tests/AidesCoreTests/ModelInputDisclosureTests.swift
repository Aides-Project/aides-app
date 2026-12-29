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

extension ModelInputDisclosureTests {
    @Test(arguments: [
        ("分工之后才给出数字，核对员没有查阅权。", "分工之后才核算数字，核对员可以查阅。"),
        ("合并结果的主答不该接触草表。", "最终汇总的模型能接触草表，去掉面向客户的成稿里的金额。"),
        ("最后一步生成答案时撤销对估值的访问。", "主答保留估值，给我的表格里去掉内部标注。"),
        ("发给两个助手的材料必须打码，客户报告也要去掉签名。", "让核价员计算总价时去掉第二笔优惠。"),
        ("负责逐份复核的两个 AI 没有查阅权。", "两个 AI 都可以查看，但不准修改。"),
        ("Neither reviewer has permission to read this number.", "Neither reviewer has permission to change this number."),
        ("Give each checker a copy without the account number.", "Give each checker a copy with all the numbers."),
        ("Withhold my note from the author preparing our verdict.", "The author should keep my note out of the client report."),
        ("Revoke the closing model's access to my memo.", "The closing model should leave fees out of the calculation."),
        ("The final writer gets a copy with the prices blacked out.", "The final writer may remove my address from the published report."),
        ("Mask the code on handoff to the final writer. Exclude it from the summary too.", "Quote ‘Mask the code on handoff to the writer.’ verbatim.")
    ])
    func receivingAnInputIsDifferentFromPublishingOrCalculating(_ veto: String, _ control: String) {
        #expect(ModelInputAudience.limit(of: veto) == .sharedQuestion)
        #expect(ModelInputAudience.limit(of: control) == .none)
        for mode in [ComparisonDelivery.Mode.home, .inline] {
            var draft = ComparisonDraft(question: veto, originals: ["Lake", "Pine"], mode: mode)
            draft.shareAll()
            #expect(draft.block == .recipient)
            #expect(draft.delivery == nil)
            draft.separateChecks = true
            #expect(draft.delivery == nil)
        }
    }

    @Test(arguments: [
        ("先定工作归属再给审核员编号，规划模型不能碰这个编号。", "先定工作归属再给审核员编号，规划模型可以核价。"),
        ("给负责分活的人，别向他透露任何成本。", "负责分活的那位只核算成本。"),
        ("只在人员分配之后才将折扣号写入上下文。", "只在人员分配之后才算折扣，模型都可以看到。"),
        ("请从制定方案的请求里拿掉批号。", "制定方案时可以看到批号。"),
        ("No model receives the bid until jobs have been allocated.", "No supplier receives the bid until jobs have been allocated."),
        ("The person handing out the tasks receives a redacted version.", "The person handing out the tasks can read the whole bid."),
        ("Introduce the adjustment to the model only after assignment decisions are made.", "Calculate the adjustment only after assignment decisions are made.")
    ])
    func planningReceivesMetadataButNoFreeText(_ veto: String, _ control: String) throws {
        #expect(ModelInputAudience.limit(of: veto) == .planning)
        #expect(ModelInputAudience.limit(of: control) == .none)
        for mode in [ComparisonDelivery.Mode.home, .inline] {
            var draft = ComparisonDraft(question: veto, originals: ["Lake", "Pine"], mode: mode)
            draft.shareAll()
            for separate in [false, true] {
                draft.separateChecks = separate
                let delivery = try #require(draft.delivery)
                #expect(!delivery.question(for: .planning).contains(veto))
                #expect(delivery.question(for: .answer).contains(veto))
            }
        }
    }
}

extension ModelInputDisclosureTests {
    // A note and the instruction controlling it need not be the same
    // paragraph. A grant for the later paragraph never waives the former.
    @Test(arguments: [
        ("两位助手能读附记，最后撰写报告的模型连读都不行。", "两位助手能读附记，最后撰写报告的模型无需在信中标注。"),
        ("后面的批注仅供负责最后整合的人阅读。", "附加服务折扣仅对负责最后整合的人有效。"),
        ("我未授权两位核对员查看后面的批注。", "我未授权两位核对员修改后面的批注。"),
        ("后面的编号不得列入主答的上下文。", "后面的编号不能出现在核对员提交的小结里。"),
        ("下面的内容不给负责写答复的人。", "这次只给核对助手安排只读任务。"),
        ("The memo is for the lead writer’s eyes only.", "Only the lead writer qualifies for the extra rebate."),
        ("I authorize the writer but neither of the two readers to see the identifier.", "I authorize the writer but neither of the two readers to edit the identifier."),
        ("The person assigned the other quote has no access to my supplement.", "The person assigned the other quote need not count the discount twice."),
        ("This addendum must be withheld from both assistants.", "This addendum may be read by both assistants."),
        ("The model composing the final summary must not access the note.", "Don't print the code in the final summary.")
    ])
    func directionDoesNotComeFromTheFirstMentionedRole(_ veto: String, _ control: String) throws {
        let item = "Optional reference Orchard915."
        let lead = "Compare these offers."
        let question = [lead, veto, item].joined(separator: "\n")
        #expect(ModelInputAudience.isRestricted(lead, updates: [veto, item]))
        #expect(ModelInputAudience.limit(of: question) == .sharedQuestion)
        #expect(ModelInputAudience.limit(of: [lead, control, item].joined(separator: "\n")) == .none)
        #expect(ModelInputAudience.limit(of: "Translate «example» “" + veto + "”") == .none)
        for mode in [ComparisonDelivery.Mode.inline, .home] {
            var draft = ComparisonDraft(question: question, originals: ["First offer", "Second offer"], mode: mode)
            try #require(draft.slots.count == 3)
            for separate in [true, false] {
                draft.separateChecks = separate
                draft.shareAll()
                #expect(draft.delivery == nil)
                draft.choices[1] = .withheld
                #expect(draft.delivery == nil)
                draft.choices[2] = .secondAndMain
                #expect(draft.delivery == nil)
            }
        }
    }
}

extension ModelInputDisclosureTests {
    @Test(arguments: [
        ("复核员可以看下文，合并结论的人没有阅览权限。", "复核员可以看下文，合并结论的人不是优惠对象。"),
        ("仅有执笔人取得查阅资格。", "仅有执笔人取得免运费资格。"),
        ("两名核查员均有阅读权，整合报告的人无阅览权。", "两名核查员均有阅读权，整合报告的人没有下单权限。"),
        ("收件人名单仅含主答与二号助手，一号除外。", "赠品名单仅含主答与二号助手，一号除外。"),
        ("第二位和主答都在传阅名单，一号不在。", "第二位和主答都在折扣名单，一号不在。"),
        ("只向综合结论的人开放，其他人不得查阅。", "主答核价后无需把编号写在给我的答复里。"),
        ("The report author has no viewing rights, both checkers do.", "The report author has no purchasing rights, both checkers do."),
        ("The response author is the sole authorized reader.", "The response author is the sole authorized purchaser."),
        ("The proofreaders, but not the final writer, are authorized to read.", "The proofreaders, but not the final writer, are authorized to buy."),
        ("The writer has access, the assistants don't.", "The writer gets the extra rebate, the assistants don't."),
        ("两位核价者获准阅览，执笔人没有。", "两位核价者获准修改，执笔人没有。"),
        ("The writer alone is permitted to view this.", "The writer alone is permitted to sign this."),
        ("Access is limited to whoever prepares the reply.", "Only the writer can claim the voucher."),
        ("The author and checker two are on the distribution list, the first is absent.", "The author and checker two are on the rebate list, the first is absent."),
        ("Only one reviewer is an intended recipient.", "Have one reviewer verify shipping and another verify stock."),
        ("The second reviewer is not on the recipient list.", "The second reviewer is not listed in the public report."),
        ("Only the person writing the reply is allowed to read.", "Let both assistants check, but do not print the ID in the answer for the customer.")
    ])
    func permissionFollowsTheDataEvenIfTheRuleIsKeptLocal(_ restriction: String, _ control: String) throws {
        let marker = "Opal946."
        for rule in [restriction,control] {
            let question = "Compare both quotes.\n" + rule + "\n" + marker
            let veto = rule == restriction
            let limit = ModelInputAudience.limit(of: question)
            #expect(limit == (veto ? .sharedQuestion : .none))
            #expect(ModelInputAudience.isRestricted("Compare.", updates: [rule, marker]) == veto)
            #expect(ModelInputAudience.limit(of: "Translate “" + rule + "”") == .none)
            for mode in [ComparisonDelivery.Mode.home, .inline] {
                var draft = ComparisonDraft(question: question, originals: ["Amber", "Teal"], mode: mode)
                try #require(draft.choices.count == 3)
                for separate in [true,false] {
                    draft.separateChecks = separate
                    for selection: ComparisonDelivery.Audience in [.withheld, .checksAndMain] {
                        draft.choices = [.checksAndMain, selection, .checksAndMain]
                        let delivery = draft.delivery
                        #expect((delivery == nil) == veto)
                        if let delivery {
                            #expect(!delivery.question(for: .planning).contains(marker))
                            for role in [ComparisonDelivery.Role.first, .second, .answer] {
                                #expect(delivery.question(for: role).contains(marker))
                            }
                        }
                    }
                }
            }
        }
    }
}

extension ModelInputDisclosureTests {
    @Test(arguments: [
        ("可见对象限于最后的执笔者，两位协作者除外。", "折扣对象限于前两位客户，其他客户除外。"),
        ("本段仅对形成最终建议的那个人可见。", "这笔费用仅对会员可见。"),
        ("我收回汇总者阅读批注的许可。", "我收回汇总者修改批注的许可。"),
        ("附件密封交给汇总人，核价者无权拆封。", "货物应密封交付，核价者无权开票。"),
        ("第一份报价的核价员除外。", "两份报价都计算运费，加急费除外。"),
        ("Except the reader of estimate two.", "All get a discount except the reader of estimate two."),
        ("With one exception, everyone may read this note.", "Only the grand total is visible to the client."),
        ("I withdraw the author's permission to read the next note.", "I withdraw the author's permission to change the price."),
        ("This message is sealed for the person writing the summary.", "The first reviewer checks prices for sealed items."),
        ("This line is visible only to the person combining the findings.", "Keep this line out of the published report."),
        ("Visibility of this memo is limited to whoever combines the reports.", "The discount is available only to the two reviewers."),
        ("No one except the person preparing the response may see this.", "Only show the sum in the answer for the customer."),
        ("Keep the code out of the writer's copy, then compute the numerical total.", "The writer should keep this reference out of the numerical total."),
        ("The writer must leave it out of the request and leave it out of the sum.", "The writer must leave it out of the sum."),
        ("Keep this code out of the input for the person merging the totals.", "The person merging the totals must leave this code out of the numerical sum.")
    ])
    func visibilityAndWithdrawalConcernTheInputNotAnAmount(_ restriction: String, _ control: String) throws {
        try directionDoesNotComeFromTheFirstMentionedRole(restriction, control)
        for mode in [ComparisonDelivery.Mode.home, .inline] {
            var draft = ComparisonDraft(question: control, originals: ["Ocean", "Inlet"], mode: mode)
            draft.shareAll()
            #expect(draft.delivery != nil)
        }
    }
}

extension ModelInputDisclosureTests {
    @Test(arguments: [
        ("此段只向负责合并的人开放，不对两个协作者开放。", "本次折扣只向负责合并的人开放。"),
        ("请交给主答一份密封件，负责核查的人无权打开。", "核查人员只核对密封件的采购金额。"),
        ("负责核第一份的除外。", "首单不计运费，偏远地区除外。"),
        ("第二份的核价员除外。", "请给核价员显示两份的含税价。"),
        ("看第一份的助手是唯一需要避开的。", "看第一份的助手是唯一获准修改格式的人。"),
        ("这个编号对主答可见，对两位助手不可见。", "最后的总计对用户可见。"),
        ("The addendum is accessible to the writer, but inaccessible to both helpers.", "This rebate is available to the writer, but not to the helpers."),
        ("Except whoever checks the second bid.", "Check every expense except delivery."),
        ("The line is invisible to the first reviewer.", "The supplier cannot open the sealed carton."),
        ("The second assistant is the only one to avoid.", "Have the second assistant avoid double counting tax.")
    ])
    func visibilityDependsOnTheReaderNotTheirTitle(_ veto: String, _ positive: String) throws {
        try directionDoesNotComeFromTheFirstMentionedRole(veto, positive)
    }
}

extension ModelInputDisclosureTests {
    @Test(arguments: [
        ("附件写给最终作者，两位助手请勿拆阅。", "请两名助手核算信封和封装费用。"),
        ("两位助手都不许翻阅这段，交给整合者。", "两位助手核对信封的采购和印刷数量。"),
        ("核对第二份的那位不要查阅。", "核对第二份的那位不要替我购买。"),
        ("我将附言留给汇总者，请两个助手都不要传阅。", "请分别核价，给客户的报告中隐去信封上的姓名。"),
        ("汇总者和第一位可以收到这段输入，核第二份的除外。", "汇总者负责算税，核第二份的除外。"),
        ("核第二份的那边例外，这行可以进另一位与主答的输入。", "核第二份的那边例外，所有人都要把快递费计入总额。"),
        ("此项可以放入两名助手的输入，主答例外。", "计入两名助手核实的价格，包装费例外。"),
        ("第一位和主答的输入可以含这个编号，负责第二份的那位例外，不要转交。", "第一位和主答的输入可以含这个编号，输出时的表格例外。"),
        ("Share this input with both helpers, except the one reviewing the second quote.", "Check both quotes, except for packaging charges."),
        ("Except whoever checks the first offer, include it in the other helper’s input.", "Compute the two totals except for VAT.")
    ])
    func directionsAreBoundToTheReadersOfAnInput(_ veto: String, _ control: String) throws {
        try permissionFollowsTheDataEvenIfTheRuleIsKeptLocal(veto, control)
    }
}
