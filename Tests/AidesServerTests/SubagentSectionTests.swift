@testable import AidesServer
import Foundation
import Testing

/// All material is invented here. Full sections, including their revisions
/// and exceptions, must stay together even when they contain many sentences.
struct SubagentSectionTests {
    private func checkPair(_ text: String, shared: [String], first: [String], second: [String]) throws {
        let input = SubagentMessage(text)
        try #require(input.canProject)
        let entries = try JSONDecoder().decode([[String: String]].self, from: Data(input.menu.utf8))
        #expect(entries.compactMap { $0["source"] } == ["I1", "I2"])
        let common = try input.project(source: nil)
        let left = try input.project(source: "I1")
        let right = try input.project(source: "I2")
        for line in shared {
            #expect(common.contains(line) && left.contains(line) && right.contains(line))
        }
        for (own, other, lines) in [(left, right, first), (right, left, second)] {
            var rest = own[...]
            for line in lines {
                let location = try #require(rest.range(of: line))
                rest = rest[location.upperBound...]
                #expect(!common.contains(line) && !other.contains(line))
            }
        }
        #expect(throws: SubagentProtocol.Invalid.self) { _ = try input.project(source: "message") }
        #expect(throws: SubagentProtocol.Invalid.self) { _ = try input.project(source: "I3") }
    }

    @Test func chineseQuotesKeepTheirRevisionTaxAndExceptions() throws {
        let text = """
        请分别核对两份报价单，按含税总价比较。
        共同预算为 16,500 元。不要下单。

        报价单甲
        供应商：云杉。修订号：YS-84。
        数量：17 件。未税单价：670.50 元。
        税率：13%。

        运输费另收 96 元，已含税。

        报价单乙
        供应商：银杏。修订号：YX-27。
        数量：19 件。未税单价：615.75 元。
        税率：6%。

        运费已包含，返还 38 元。
        """
        try checkPair(text, shared: ["按含税总价比较", "16,500 元", "不要下单"],
                      first: ["报价单甲", "云杉", "YS-84", "17 件", "670.50", "13%", "96 元"],
                      second: ["报价单乙", "银杏", "YX-27", "19 件", "615.75", "6%", "38 元"])
        let input = SubagentMessage(text)
        #expect(!input.allows(goal: "检查乙方编号 YX-27", source: "I1"))
        #expect(!input.allows(goal: "核对云杉的运费", source: "I2"))
    }

    @Test func englishQuotationsKeepMultipleParagraphsAndAnOverallCap() throws {
        let text = """
        Compare the quotes after tax. Do not contact vendors.
        Shared budget: USD 9,800.

        Quote A
        Juniper revision JP-73. Quantity: 24.
        Unit price: USD 317.25. Tax rate: 7.5%.

        Freight is USD 114. Offer expires on 14 May.

        Quote B
        Cypress revision CY-54. Quantity: 28.
        Unit price: USD 262.60. Tax rate: 9.2%.

        Freight is included. Offer expires on 21 June.
        """
        try checkPair(text, shared: ["Compare the quotes after tax", "Do not contact vendors", "USD 9,800"],
                      first: ["Quote A", "Juniper", "JP-73", "24", "317.25", "7.5%", "114", "14 May"],
                      second: ["Quote B", "Cypress", "CY-54", "28", "262.60", "9.2%", "included", "21 June"])
    }

    @Test func projectHeadingsDoNotSplitAtOrdinaryFields() throws {
        let text = """
        Review both projects against the same deadline. Do not schedule anything.

        Project A
        Revision: OR-31
        Title: Orchid
        Owner: Mira
        Gate: packaging approved. Inspection pending.

        Project B
        Revision: LY-62
        Title: Lily
        Owner: Teo
        Gate: sample missing. Inspection waived.
        """
        try checkPair(text, shared: ["same deadline", "Do not schedule anything"],
                      first: ["Project A", "OR-31", "Orchid", "Mira", "packaging approved", "Inspection pending"],
                      second: ["Project B", "LY-62", "Lily", "Teo", "sample missing", "Inspection waived"])
    }

    @Test func twoLabeledQuotesOnOneLineKeepTheirInternalFields() throws {
        let text = "Compare the two prices. A: Spruce rev S73, unit 42.75, tax 5%; B: Pine rev P94, unit 45.20, tax 8%."
        try checkPair(text, shared: ["Compare the two prices"],
                      first: ["A:", "Spruce", "S73", "42.75", "5%"],
                      second: ["B:", "Pine", "P94", "45.20", "8%"])
    }

    @Test func chinesePartyLabelsAreBoundariesEvenWithExtraPunctuation() throws {
        let text = "只读核对两份报价。甲方：白桦版本 BH-82。单价 326.50 元，税率 9%；乙方：梧桐版本 WT-15。单价 347.25 元，税率 3%。"
        try checkPair(text, shared: ["只读核对两份报价"],
                      first: ["甲方", "白桦", "BH-82", "326.50", "9%"],
                      second: ["乙方", "梧桐", "WT-15", "347.25", "3%"])
    }

    @Test func ordinaryInstructionsRemainOneSharedMessage() throws {
        for text in [
            "Read the selected sources. Cross-check the dates. Explain any uncertainty. Leave the records unchanged.",
            "  Start with the latest revision.\r\nThen summarize any conflicting claims.\r\nFinish with a concise recommendation.  ",
            "先阅读资料。把不一致的地方列出来。最后告诉我还缺什么。不要写入。"
        ] {
            let input = SubagentMessage(text)
            #expect(input.menu.isEmpty)
            #expect(try input.project(source: "message").utf8.elementsEqual(text.utf8))
            #expect(try input.project(source: nil).utf8.elementsEqual(text.utf8))
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try input.project(source: "I1") }
        }
    }
}
