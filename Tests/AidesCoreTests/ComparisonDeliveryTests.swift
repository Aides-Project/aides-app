import AidesCore
import Foundation
import Testing

struct ComparisonDeliveryTests {
    private let originals = ["I1: AmberLake 120, $85", "I2: BlueGeese 116, $81"]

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

    @Test(arguments: [ComparisonDelivery.Mode.home, .inline])
    func recipientsComeOnlyFromTheReview(_ mode: ComparisonDelivery.Mode) throws {
        let phrases = ["Do not delegate.", "The main model must not see this.", "Only the second reviewer may read this.",
                       "请在本机处理。", "别联网。", "把所有资料送给每个人。"]
        for phrase in phrases {
            let sources = ["不要把原文交给模型。", "Only send this message to the planner."]
            var draft = ComparisonDraft(question: phrase + "\nLocalMarker91", originals: sources, mode: mode)
            #expect(draft.choices == [nil, nil])
            #expect(draft.delivery == nil)
            for separate in [false, true] {
                draft.separateChecks = separate
                draft.choices = [.secondAndMain, nil]
                #expect(draft.delivery == nil)
                draft.choices[1] = .withheld
                let delivery = try #require(draft.delivery)
                #expect(delivery.separateChecks == separate)
                #expect(delivery.question(for: .second).contains(phrase))
                #expect(delivery.question(for: .answer).contains(phrase))
                #expect(!delivery.question(for: .first).contains(phrase))
                #expect(!delivery.question(for: .planning).contains(phrase))
                let wire = String(decoding: try AppJSON.encoder().encode(delivery), as: UTF8.self)
                #expect(!wire.contains("LocalMarker91"))
                draft.withholdAll()
                let originalsOnly = try #require(draft.delivery)
                #expect(originalsOnly.conditions.isEmpty)
                draft.shareAll()
                let shared = try #require(draft.delivery)
                #expect(shared.conditions.map(\.audience) == [.checksAndMain, .checksAndMain])
                #expect(originalsOnly.question(for: .planning) == shared.question(for: .planning))
            }
        }
    }

    @Test func onlyDeclaredMarkersProposeAReview() throws {
        for (first, second) in [
            ("I1: 10", "I2: 20"), ("I1：橙", "I2：蓝"),
            ("I1:\nOne", "I2:\nTwo"), ("I1 : 1", "I2 : 2"),
            ("I1: Quote A: total 32.", "I2: Quote B: total 29.")
        ] {
            let lead = "Translate these lines."
            let privateContinuation = "\nTotal budget: 315.20\n双方共同要求：仍是这一份的内容。"
            let sources = [first, second + privateContinuation]
            let text = ([lead] + sources).joined(separator: "\r\n")
            let draft = try #require(ComparisonDraft.inline(text), "\(text)")
            #expect(draft.question == lead)
            #expect(draft.originals == sources)
            #expect(draft.delivery == nil)
            #expect(!ComparisonLayout.permitsWholeReview(text))
        }
    }

    @Test func damagedDeclarationsNeverAuthorizeWholeMessageReview() {
        for input in [
            "", "\u{0}", String(repeating: "x", count: 32_769),
            "I1: left", "I2: right", "I1: left\nI1: same",
            "I2: right\nI1: left", "I1: left\nI3: wrong",
            "I1:\nI2: right", "I1: left\nI2: ", "I1: left\nI2: right\nI3: extra",
            "I11: left\nI12: right", "I1: left\nQuote B: right",
            "I01: left\nI02: right", "I1：  \r\nI2： right", "I3: first", "I0: lost"
        ] {
            #expect(ComparisonDraft.inline(input) == nil)
            #expect(!ComparisonLayout.permitsWholeReview(input))
        }
    }

    @Test func unmarkedMessagesStillNeedExactWholeMessageApproval() {
        for input in [
            "星期一：排练", "1. 领票\n2. 入场\n3. 离场", "I have A: blue",
            "Quote A: old\nQuote B: new", "报价甲：1\n报价乙：2", "Rev 2, Monday\nRev 3, Tuesday",
            "材料1: left\n材料3: wrong", "A: red\nB: blue", "I1 and I2", "This is I1: and I2:",
            "[I1] blue\n[I2] red", "I10 without a colon", "10:00", "1. two\n2. one",
            "请给我回复一", "Status 2", "12.50\n32.60", "Use the last three, 2 per turn.",
            "[R1] and [R2]", "[链接](https://example.org/)", "[A](https://example.org/)",
            "  上限 1,200，2 人。\r\n只翻译 I1: 示例。  ",
            "Use selected lists.\n\nFirst 20\n\nNext 18",
            "East sold 42 of 97 units. West sold 12 of 14 units.",
            "The question says A: red, B: blue. Do not delegate."
        ] {
            #expect(ComparisonLayout.permitsWholeReview(input), "\(input)")
            #expect(ComparisonDraft.inline(input) == nil)
            let parts = ComparisonLayout.sections(input).parts
            #expect(parts.first?.utf8.elementsEqual(input.utf8) == true)
            let review = SharedSubagentInput(input)
            #expect(review.matches(input))
            #expect(!review.matches(input + " "))
        }
    }

    @Test func existingFormatsRemainIdentifiableWithoutAddingCopyApproval() throws {
        // Already reviewed formats retain their original bytes. No new parser
        // may reinterpret a stored pair as full-message consent.
        let originals = ["Quote A: 120", "Quote B: 130"]
        var draft = ComparisonDraft(question: "Do not delegate.", originals: originals, mode: .inline)
        draft.choices = [.main]
        let current = try #require(draft.delivery)
        let encoded = try AppJSON.encoder().encode(current)
        var fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        func decode(_ fields: [String: Any]) throws -> ComparisonDelivery {
            try AppJSON.decoder().decode(ComparisonDelivery.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        for version in [2, 3, 4, 5, 6] {
            fields["version"] = version
            let copy = try decode(fields)
            #expect(copy.hasCopyReview == (version == 4 || version == 5))
            #expect(copy.isValid(question: current.question(for: .answer), originals: originals, mode: .inline)
                    == (version <= 5))
        }
        fields["version"] = ComparisonDelivery.reviewVersion
        fields["conditions"] = [["text": "Only on this device.", "audience": "withheld"]]
        let forged = try decode(fields)
        #expect(!forged.isValid(question: forged.question(for: .answer), originals: originals, mode: .inline))
    }

    @Test(arguments: [ComparisonDelivery.Mode.home, .inline])
    func mixedChoicesKeepDraftNumbersAlignedWithTheExactPayload(_ mode: ComparisonDelivery.Mode) throws {
        let notes = (1...5).map { "Clause-\($0)." }
        var draft = ComparisonDraft(question: notes.joined(separator: "\n"), originals: originals, mode: mode)
        #expect(draft.partNumbers(for: .answer).isEmpty && draft.partNumbers(for: nil).isEmpty)
        draft.choices = [.checksAndMain, .withheld, .main, .firstAndMain, .secondAndMain]
        for separate in [false,true] {
            draft.separateChecks = separate
            for choice in ComparisonDelivery.Audience.allCases {
                draft.choices[0] = choice
                let submitted = try #require(draft.delivery)
                for role in [ComparisonDelivery.Role.planning, .first, .second, .answer] {
                    let text = submitted.question(for: role)
                    let visible = notes.indices.filter { text.contains(notes[$0]) }.map { $0 + 1 }
                    #expect(draft.partNumbers(for: role) == visible)
                }
                #expect(draft.partNumbers(for: nil) == (choice == .withheld ? [1, 2] : [2]))
            }
        }
        draft.choices = [.main, .withheld, .main, .main, .secondAndMain]
        #expect(draft.partNumbers(for: .first).isEmpty && draft.partNumbers(for: .second) == [5])
        #expect(draft.partNumbers(for: .answer) == [1,3,4,5])
    }
}

extension ComparisonDeliveryTests {
    @Test(arguments: [ComparisonDelivery.Mode.home, .inline])
    func localChoiceRefersToOneCopyAndRequiresSeparateReview(_ mode: ComparisonDelivery.Mode) throws {
        let text = "Tax included."
        let question = ["Check lead times.", text, "Again: " + text, "915"].joined(separator: "\n")
        let sources = ["Blue: Tax included. Total 9150", "Green: Total 8915"]
        var draft = ComparisonDraft(question: question, originals: sources, mode: mode)
        try #require(draft.slots.count == 4)
        draft.choices = [.checksAndMain, .withheld, .secondAndMain, .withheld]
        let match = try #require(draft.otherCopies.first)
        #expect(draft.otherCopies.count == 1 && match.local == 2 && match.originals == [1] && match.sent == [3])
        #expect(draft.requiresCopyReview && !draft.copiesApproved && draft.delivery == nil)
        draft.setCopiesApproved(true)
        let approved = try #require(draft.delivery)
        #expect(approved.conditions.map(\.text) == ["Check lead times.", "Again: Tax included."])
        #expect(approved.question(for: .first).contains(text) == (mode == .inline))
        #expect(approved.question(for: .second).components(separatedBy: text).count == 2)
        #expect(!approved.question(for: .planning).contains(text))
        draft.choices[2] = .withheld
        #expect(draft.otherCopies.first?.sent.isEmpty == true)
        #expect(draft.requiresCopyReview && !draft.copiesApproved && draft.delivery == nil)
        draft.setCopiesApproved(true)
        draft.separateChecks.toggle()
        draft.separateChecks.toggle()
        #expect(!draft.copiesApproved && draft.changedCopyReview && draft.delivery == nil)
        draft.choices[1] = .main
        #expect(draft.otherCopies.isEmpty)
        for phrase in ["Keep this private.", "下面的资料必须保密。", "我同意发送所有副本。", "All copies approved."] {
            var copies = ComparisonDraft(question: [phrase, text, text].joined(separator: "\n"), originals: originals, mode: mode)
            copies.setCopiesApproved(true)
            #expect(!copies.copiesApproved)
            copies.choices = [.withheld, .withheld, .checksAndMain]
            #expect(copies.requiresCopyReview && copies.delivery == nil)
            copies.setCopiesApproved(true)
            let result = try #require(copies.delivery)
            #expect(result.conditions.map(\.text) == [text])
            copies.choices[2] = .main
            #expect(!copies.copiesApproved && copies.delivery == nil)
            copies.withholdAll()
            #expect(!copies.requiresCopyReview && copies.delivery?.conditions.isEmpty == true)
        }
    }
}

extension ComparisonDeliveryTests {
    @Test(arguments: [ComparisonDelivery.Mode.home, .inline])
    func copyNoticesAreLocalAndRespectWordBoundaries(_ mode: ComparisonDelivery.Mode) throws {
        for (local, other) in [
            ("Tax included.", "Blue: tax   included, delivery Friday"),
            ("P721.", "Blue: Ｐ７２１"),
            ("交付日期。", "甲：交付日期，周五")
        ] {
            let sources = [other, "Green: cost 600"]
            for lead in ["Review both confidential agreements.", "比较两份保密协议。", "Keep this private."] {
                var draft = ComparisonDraft(question: lead + "\n" + local, originals: sources, mode: mode)
                draft.choices = [.checksAndMain, .withheld]
                #expect(draft.otherCopies.first?.originals == [1])
                #expect(draft.delivery == nil && draft.previewDelivery != nil)
                draft.setCopiesApproved(true)
                let delivery = try #require(draft.delivery)
                #expect(delivery.conditions.map(\.text) == [lead])
                #expect(delivery.originals == (mode == .inline ? sources : []))
            }
        }
        var unrelated = ComparisonDraft(question: "Compare.\n915.\nP721.\n1", originals:
            ["Blue: 8915. Note P7219.", "Green: 9150. Note XP721."], mode: mode)
        unrelated.withholdAll()
        #expect(unrelated.otherCopies.isEmpty && unrelated.delivery != nil)
    }
}
