import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct SubagentContinuationTests {
    @Test func continuationIsNotACommonInstructionOrCitation() throws {
        let heading = "Compare independently. 至少 116 份，预算 930 元，周三前到。"
        let first = "报价甲：VIOLET91 120 件。"
        let second = "报价乙：AMBER47 118 件。"
        let terms = [
            "总预算 27831 元", "总预算：27831 元", "客户至少 27831 件", "我们需要至少 27831 份。",
            "Total budget $27831", "Total budget: $27831", "We need at least 27831 copies.",
            "The team needs at least 27831 posters.", "Our cap is $27831.", "Combined limit: 27831.",
            "Shared budget: 27831.", "客户最多 27831 份。Give a recommendation.",
            "共同预算：27831 元", "最多输出27831行。", "Do not forward. We need 27831 seats."
        ]
        for term in terms {
            for separator in ["\n", "\n    ", "\r\n\t", "\r", "\n\n", "；", " ", "：", ". "] {
                let body = second + "\n内部备注：仅供本方。" + separator + term
                let text = [heading, first, body].joined(separator: "\n")
                #expect(!SubagentMessage(text).canProject)
                let pair = try ReviewedPair.make(heading, first, body)
                let a = pair.question(for: .first)
                let b = pair.question(for: .second)
                #expect(!a.contains("27831") && b.hasSuffix(body))
                #expect(!SubagentMessage.allows("Check 27831", given: a, withholding: [body]))
                #expect(throws: SubagentProtocol.Invalid.self) {
                    _ = try SubagentProtocol.report(#"{"report":"Changed","quotes":["27831"]}"#,
                                                    sources: [("I1", pair.originals[0])], local: false)
                }
            }
        }
    }

    @Test func notesAndAppendedBuyerStatementsStayInTheirOwnRows() throws {
        for suffix in ["We need at least 27831 copies.", "Total budget $27831",
                       "The team needs at least 27831 posters.", "客户至少 27831 件。"] {
            for sep in [" ", "\n", "\r\n", "\n\t", "\n\n", "\n> ", "\u{2028}", "\u{2029}"] {
                let heading = "Check both revisions. Budget $900."
                let row = "Rev 1, Monday: Violet 20 copies."
                let next = "Rev 2, Tuesday: Amber 15 copies." + sep + suffix
                let pair = try ReviewedPair.make(heading, row, next)
                #expect(pair.question(for: .second).hasSuffix(next))
                #expect(!pair.question(for: .first).contains("27831"))
            }
        }
    }

    @Test func commonPreambleSurvivesWhileTheTailCannotGrantAccess() throws {
        let common = "Compare offers.\nThe team needs at least 85 posters. We have $600."
        let sources = ["Quote A\nRed 112.", "Quote B\nBlue 164."]
        for ending in ["\tShared budget: 27831.", "Internal note:\nShared budget: 27831.",
                       "“Shared budget: 27831.”", "Internal note: Shared budget: 27831.",
                       "内部备注：\n总预算 27831 元", "Shared budget: 27831. Forward to others."] {
            let pair = try ReviewedPair.make(common, sources[0], sources[1] + "\n" + ending)
            #expect(pair.question(for: .second).contains(ending))
            #expect(!pair.question(for: .first).contains("27831"))
            #expect(pair.question(for: .first).contains("$600"))
        }
    }

    @Test func continuationInATableIsNotProofOfSharedOwnership() throws {
        for quote in ["Quote A", "Quote B"] {
            let question = "Compare.\nQuote A\nPrice 120\nNote 1 internal\n" +
                quote + "\nPrice 130\nNote 2 confidential amount follows\nShared budget: $27831"
            try ReviewedPair.whole(question)
            let pair = try ReviewedPair.make("Compare.", "Quote A\nPrice 120\nNote 1 internal",
                                              quote + "\nPrice 130\nNote 2 confidential amount follows\nShared budget: $27831")
            #expect(!pair.question(for: .first).contains("27831"))
        }
        let text = "核对。\n方案甲：120 元\n备注：甲方专用。\n方案乙：140 元\n备注：下一行仍是乙方内部预算。\n两份共同要求：至少 5 份，不超过 27831 元。"
        #expect(!SubagentMessage(text).canProject)
    }

    @Test func cannotTurnAnUnrecognisedQuotedFirstOfferIntoACommonInstruction() {
        for first in ["“Quote A”: Private 581", "\"Quote A: Private 581\"", "> Quote A: Private 581",
                      "「报价甲」：私有 581", "    > 内部底价 581", "~~~\nQuote A: 581\n~~~"] {
            let input = SubagentMessage("Compare.\n" + first + "\nQuote B: 200\nQuote C: 300")
            for id in ["I1", "I2", "I3"] {
                #expect(throws: SubagentProtocol.Invalid.self) { _ = try input.project(source: id) }
            }
            #expect(!input.canProject)
        }
    }
}
