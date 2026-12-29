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

extension ComparisonDeliveryTests {
    @Test(arguments: [
        "Do not show the following supplement to either reviewer.",
        "Neither reviewer may read the originals.",
        "Please don’t send my note below to the assistants.",
        "我没有授权两位核对员阅读以下补充说明。",
        "下面的附注不要交给两位助手看。"
    ])
    func withheldSupplementIsNeverAnApprovalToSendAnUnassignedPart(_ restriction: String) throws {
        let lead = "Compare arrival dates."
        let note = "备注 PrivateMarker752。"
        let question = [lead, restriction, note].joined(separator: "\n")
        for mode in [ComparisonDelivery.Mode.home, .inline] {
            var draft = ComparisonDraft(question: question, originals: originals, mode: mode)
            #expect(draft.delivery == nil)
            if restriction.contains("originals") {
                draft.withholdAll()
                #expect(!draft.requiresWithholding && draft.block == .recipient && draft.delivery == nil)
                continue
            }
            try #require(draft.requiresWithholding && draft.block == nil && draft.choices.count == 3)
            for separate in [false, true] {
                draft.separateChecks = separate
                draft.shareAll()
                #expect(draft.delivery == nil)
                draft.withholdAll()
                let approved = try #require(draft.delivery)
                #expect(approved.conditions.isEmpty)
                let wire = String(decoding: try AppJSON.encoder().encode(approved), as: UTF8.self)
                for text in [wire] + [.planning, .first, .second, .answer].map({ approved.question(for: $0) }) {
                    #expect(!text.contains(lead) && !text.contains(restriction) && !text.contains(note))
                }
                for i in draft.choices.indices {
                    for override: ComparisonDelivery.Audience? in [nil, .main, .firstAndMain, .secondAndMain, .checksAndMain] {
                        draft.withholdAll()
                        draft.choices[i] = override
                        #expect(draft.delivery == nil)
                    }
                }
            }
        }
    }

    @Test func withheldSupplementDoesNotExcuseOtherRestrictionsOrDuplicateText() {
        let header = "Do not show the following supplement to either reviewer."
        let text = "\n" + header + "\nReference Amber883."
        let vetoes = ["The main model must not see the next note.", "Do not let the second reviewer see an original.",
                      "Do not delegate.", "请在本机处理，禁止调用云模型。", "The second reviewer cannot read this file."]
        let conflicts = vetoes.map { $0 + text } + vetoes.map { text + "\n" + $0 } +
            [header, header + " Amber883.", header + "\n" + header + "\nAmber883.", "Main model must not see the supplement.\nAmber883."]
        for question in conflicts {
            var draft = ComparisonDraft(question: question, originals: originals, mode: .home)
            draft.withholdAll()
            #expect(!draft.requiresWithholding && draft.delivery == nil, "\(question)")
        }
        for part in ["Amber883", "Ａmber８８３", "Amber-883", "未公开代号Amber883"] {
            for note in ["Reference Amber883.", "代号Amber883。"] {
                var draft = ComparisonDraft(question: header + "\n" + note, originals: [originals[0] + part, originals[1]], mode: .inline)
                draft.withholdAll()
                #expect(!draft.requiresWithholding && draft.delivery == nil)
            }
        }
    }
}

extension ComparisonDeliveryTests {
    @Test(arguments: [ComparisonDelivery.Mode.home, .inline])
    func withheldSupplementCannotExposeTheSameSecretInAnOriginal(_ mode: ComparisonDelivery.Mode) throws {
        let header = "Arrival dates\nDo not show the following supplement to either reviewer:\n"
        for (label, secret) in [("项目紫鹭计划", "保密代号是紫鹭计划。"), ("出库编号为 27831", "工单编号A27831。")] {
            for order in [[label, originals[0]], [originals[0], label]] {
                var draft = ComparisonDraft(question: header + secret, originals: order, mode: mode)
                draft.withholdAll()
                #expect(draft.block == .recipient && draft.delivery == nil)
            }
        }
        let restricted = "The main model must not read this original."
        for question in ["Compare.", header + "A9728."] {
            var draft = ComparisonDraft(question: question, originals: [restricted, originals[0]], mode: mode)
            draft.withholdAll()
            #expect(draft.block == .recipient && draft.delivery == nil)
        }
        let sample = "Public example: “" + restricted + "”"
        var allowed = ComparisonDraft(question: "Compare.", originals: [sample, originals[0]], mode: mode)
        allowed.withholdAll()
        try #require(allowed.delivery != nil)
    }
}

extension ComparisonDeliveryTests {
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
    func localChoiceRefersToOneCopyAndCannotWaiveConfidentiality(_ mode: ComparisonDelivery.Mode) throws {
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
        for veto in ["Keep this private.", "下面的资料必须保密。", "任何人都不许知道下面的报价。",
                     "下一段不可透露给别人。", "No one may read the following detail.",
                     "This note cannot be disclosed to anyone."] {
            var protected = ComparisonDraft(question: veto + "\n" + text, originals: sources, mode: mode)
            protected.withholdAll()
            protected.setCopiesApproved(true)
            #expect(!protected.copiesApproved)
            #expect(protected.disclosureConflict && protected.delivery == nil)
            protected.shareAll()
            #expect(protected.delivery == nil)
            #expect(protected.disclosureConflict || protected.block == .recipient)
            var copies = ComparisonDraft(question: [veto, text, text].joined(separator: "\n"), originals: originals, mode: mode)
            copies.choices = [.withheld, .withheld, .checksAndMain]
            #expect(copies.disclosureConflict && copies.delivery == nil)
            copies.shareAll()
            #expect(copies.delivery == nil)
            #expect(copies.disclosureConflict || copies.block == .recipient)
            copies.withholdAll()
            #expect(!copies.disclosureConflict)
            // An independent recipient veto on the full question survives
            // even when the duplicate has no outbound copies left.
            #expect((copies.delivery != nil) == (copies.block == nil))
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
                if lead == "Keep this private." {
                    #expect(draft.disclosureConflict && draft.delivery == nil)
                } else {
                    #expect(draft.delivery == nil && draft.previewDelivery != nil)
                    draft.setCopiesApproved(true)
                    let delivery = try #require(draft.delivery)
                    #expect(delivery.conditions.map(\.text) == [lead])
                    #expect(delivery.originals == (mode == .inline ? sources : []))
                }
            }
        }
        var unrelated = ComparisonDraft(question: "Compare.\n915.\nP721.\n1", originals:
            ["Blue: 8915. Note P7219.", "Green: 9150. Note XP721."], mode: mode)
        unrelated.withholdAll()
        #expect(unrelated.otherCopies.isEmpty && unrelated.delivery != nil)
    }
}
