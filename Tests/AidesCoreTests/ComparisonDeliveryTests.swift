import AidesCore
import Foundation
import Testing

struct ComparisonDeliveryTests {
    private let originals = ["报价甲：AmberLake 120, $85", "报价乙：BlueGeese 116, $81"]

    @Test(arguments: [ComparisonDelivery.Mode.home, .inline])
    func onlyApprovedBytesCanTravel(_ mode: ComparisonDelivery.Mode) throws {
        let text = "NorthPrivate。\nSouthPrivate。\nBothNeed 12.50。\nFinalOnly。\nUnsentDraft。"
        var draft = ComparisonDraft(question: text, originals: originals, mode: mode)
        try #require(draft.slots.count == 5)
        #expect(draft.delivery == nil)
        draft.choices = [.firstAndMain, .secondAndMain, .checksAndMain, .main, nil]
        #expect(draft.delivery == nil)
        draft.choices[4] = .withheld
        let grant = try #require(draft.delivery)
        let encoded = try AppJSON.encoder().encode(grant)
        let decoded = try AppJSON.decoder().decode(ComparisonDelivery.self, from: encoded)
        let answer = decoded.question(for: .answer)
        #expect(decoded.isValid(question: answer, originals: originals, mode: mode))
        #expect(!decoded.isValid(question: answer, originals: Array(originals.reversed()), mode: mode))
        #expect(!decoded.isValid(question: answer + "!", originals: originals, mode: mode))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("UnsentDraft"))
        for role in [ComparisonDelivery.Role.planning, .first, .second, .answer] {
            let payload = grant.question(for: role)
            #expect(payload.contains("NorthPrivate") == (role == .first || role == .answer))
            #expect(payload.contains("SouthPrivate") == (role == .second || role == .answer))
            #expect(payload.contains("BothNeed 12.50") == (role != .planning))
            #expect(payload.contains("FinalOnly") == (role == .answer))
            #expect(!payload.contains("UnsentDraft"))
            #expect(payload.contains("AmberLake") == (mode == .inline && (role == .first || role == .answer)))
            #expect(payload.contains("BlueGeese") == (mode == .inline && (role == .second || role == .answer)))
        }
        var replacement = ComparisonDraft(question: text.replacingOccurrences(of: "UnsentDraft", with: "Other"),
                                          originals: originals, mode: mode)
        replacement.choices = draft.choices
        #expect(replacement.delivery == decoded)
        replacement.choices.swapAt(0, 1)
        let changed = try #require(replacement.delivery)
        #expect(changed != grant)
        #expect(changed.question(for: .answer).utf8.elementsEqual(answer.utf8))
        #expect(changed.question(for: .planning).utf8.elementsEqual(grant.question(for: .planning).utf8))
    }

    @Test func quotedTextAndDecimalsStayTogether() throws {
        let question = "Use “terms. Or schedule.” as a label. Max $73.50."
        let message = ([question] + originals).joined(separator: "\n")
        var draft = try #require(ComparisonDraft.inline(message))
        #expect(draft.slots == ["Use “terms. Or schedule.” as a label.", "Max $73.50."])
        #expect(draft.originals == originals)
        #expect(draft.delivery == nil)
        draft.withholdAll()
        let grant = try #require(draft.delivery)
        #expect(!grant.question(for: .answer).contains("73.50"))
        #expect(grant.conditions.isEmpty)
    }

    @Test func noBatchOperationCanOverrideAnAudienceOrDelegationVeto() {
        for question in ["Only the second reviewer may read this.", "Do not delegate.", "不要让主模型看见附记。"] {
            var draft = ComparisonDraft(question: question, originals: originals, mode: .home)
            draft.shareAll()
            #expect(draft.delivery == nil)
            draft.withholdAll()
            #expect(draft.delivery == nil)
        }
    }
}
