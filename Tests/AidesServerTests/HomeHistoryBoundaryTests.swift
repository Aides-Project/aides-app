import Testing
@testable import AidesServer

struct HomeHistoryBoundaryTests {
    private func page(_ heading: String, note: String = "") -> String {
        var rows = (1...64).map { "\($0) | rack | inventory | \(5 * $0) | 盘点" }
        if !note.isEmpty { rows.insert(note, at: 23) }
        return ([heading] + rows).joined(separator: "\n")
    }

    @Test func aCorrectionAndItsLocalReferentCanShareTheFirstAuthorizedTurn() {
        for amount in [37, 81] {
            // No record IDs. The correction and the sentence referring
            // to its subject are separated by inventory rows, not turns.
            let english = page("Correction: the amber lantern stands in the south alcove.",
                               note: "Its price is \(amount) credits, not 90.")
            let chinese = page("更正：青玉花瓶放在东室。", note: "它的价格是 \(amount) 元，不是 90 元。")
            let other = (1...5).map { page("Cabinet \($0) 清点记录") }
            #expect(HomeReplyHistory.required("What price did I give the amber lantern?",
                                               users: [english] + other) == [0])
            #expect(HomeReplyHistory.required("我之前说的青玉花瓶的价格是多少？",
                                               users: [chinese] + other) == [0])
        }
    }

    @Test func aSelfContainedOpeningDoesNotRequireDigitsOrARecordKey() {
        let english = "The cobalt cylinder is on display. Its label reads Mistral, not Tempest."
        let chinese = "翡翠砚台已经摆在台面上。它的标签是松风，不是流水。"
        #expect(HomeReplyHistory.required("What label did I give the cobalt cylinder?", users: [english]) == [0])
        #expect(HomeReplyHistory.required("我之前说的翡翠砚台的标签是什么？", users: [chinese]) == [0])
    }

    @Test func namingTheObjectDoesNotSupplyAnUnstatedValue() {
        for (question, premise, reference) in [
            ("What price did I give the amber lantern?", "The quoted price is 54 credits.",
             "Correction: use that price for the amber lantern."),
            ("我之前说的青玉花瓶的价格是多少？", "挂牌价为 54 元。", "更正：青玉花瓶沿用刚才那个价格。")
        ] {
            let dependent = page(reference)
            #expect(HomeReplyHistory.required(question, users: [dependent]) == nil)
            #expect(HomeReplyHistory.required(question, users: [premise, dependent], positions: [0, 1]) == [0, 1])
            // Withdrawal can leave a similarly worded but older record.
            // The host must not treat it as the removed predecessor.
            #expect(HomeReplyHistory.required(question, users: [premise, dependent], positions: [0, 2]) == nil)
            #expect(HomeReplyHistory.required(question, users: [dependent], positions: [2], incomplete: true) == nil)
            #expect(HomeReplyHistory.required(question, users: [], incomplete: true) == nil)
        }
    }

    @Test func outputNotationIsSeparateFromARequiredDurationOrRecord() {
        let history = [page("The copper workshop begins at 16:35.")]
        let question = "What time did I give the copper workshop?"
        for suffix in [" Write it in 24-hour format.", " Give the time in 24-hour notation."] {
            #expect(HomeReplyHistory.required(question + suffix, users: history) == [0])
        }
        #expect(HomeReplyHistory.required("What time did I give the 12-hour copper workshop? Write it in 24-hour format.",
                                           users: history) == nil)
        #expect(HomeReplyHistory.required(question + " Check record MR-480.", users: history) == nil)
        #expect(HomeReplyHistory.assess(question + " Check record MR-480.", users: history).missing == .missingIdentifier)
        let dangling = HomeReplyHistory.assess("What was the price of C-75?", users: ["Correction: use that price for C-75."])
        #expect(dangling.missing == .missingPredecessor && dangling.required == nil && dangling.position == 0)
        let offset = HomeReplyHistory.assess("What was the price of C-75?",
            users: ["Correction: use that price for C-75."], positions: [5], incomplete: true)
        #expect(offset.missing == .missingPredecessor && offset.position == 5)
        #expect(HomeReplyHistory.required("我之前说的铜艺课时间是多少？请核对记录 MR-480。",
                                           users: [page("铜艺课时间为 16:35。")]) == nil)
    }
}
