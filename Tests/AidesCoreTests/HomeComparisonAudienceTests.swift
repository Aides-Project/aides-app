import AidesCore
import Testing

struct HomeComparisonAudienceTests {
    @Test(arguments: [
        "核对已选的两份。以下补充说明只给核对第一份的助手，不能让第二位看到。\n甲的备注是紫檀。",
        "比较同一预算。以下只可让乙的助手查看，勿向甲透露。白桦。",
        "两个独立助手各读一份，不准读另一份的补充。\n第一份另附白桦。\n第二份另附银杏。",
        "仅供甲看：雪。", "只给乙：云", "别告诉第一位。", "这段「银杏」不能让乙看到。",
        "甲方专属：春", "仅第二位助手可见：夏", "不要让主模型看到这条备注。",
        "Check both selected offers. This extra note is for the first reviewer only. Do not show it to the second reviewer.",
        "Give only the second reviewer this note and do not reveal it to the first one.",
        "Two independent assistants should each see just their own note.\nNote for source 1 only: birch.\nNote for source 2 only: elm.",
        "For the second assistant’s eyes only: rain.", "Only S1 may read this.", "B only: amber.",
        "This is a private note for reviewer A.", "Hide ‘birch’ from the first reviewer.",
        "Disclose “ice” to the second reviewer only.", "The other checker must not see this.",
        "Do not tell the coordinator about this note.", "Show this only to the first reviewer.",
        "Only share this note with the first reviewer: waived."
    ])
    func reject(_ text: String) { #expect(HomeComparisonAudience.isRestricted(text)) }

    @Test(arguments: [
        "第一份和第二份各有哪些费用？不要忽略写作「打包费」或「送货费」的费用。",
        "把两份都核一下。只比较，不要让助手替我付款。", "只让第一位核对交期，第二位核对预算。",
        "请各自看自己的原件，不要代我下单。", "请比较「只给第一位助手看」和「乙方专属」两句。",
        "核对两条。仅比较价格，不要让第二位助手下单。", "只给我一个总数。对两份分别计价。",
        "Only compare the two offers. Do not let the second reviewer make a purchase.",
        "Ask each reviewer to use only their assigned source.", "Only the first reviewer should check delivery.",
        "Compare the phrases “For the second reviewer only” and “Private note for A”.",
        "Please compare these. The label is 'only for the first assistant'. Do not pay anyone.",
        "Check what each author means.\n> For the second reviewer only: gold",
        "Show the price for the first offer only. Check both originals."
    ])
    func allow(_ text: String) { #expect(!HomeComparisonAudience.isRestricted(text)) }
}
