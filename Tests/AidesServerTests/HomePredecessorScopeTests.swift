import Testing
@testable import AidesServer

struct HomePredecessorScopeTests {
    private let rows = (1...20).map { "\n\($0) | earlier | 上面 | 950" }.joined()
    private let english = "What quantity did I give the copper basket?"
    private let chinese = "我之前说的红铜提篮的数量是多少？"

    @Test func aQuestionAboutAnAuthoredStatementDoesNotBreakItsLaterPredecessorChain() {
        for first in ["I ordered 27 units of the copper basket.", "I ordered 43 units of the copper basket."] {
            for suffix in ["", " How should I display them?", " Can you put it in a sentence?"] {
                let users = [first + suffix, "Use that quantity for the afternoon.",
                             "Use that quantity for the copper basket.", "Explain a compass."]
                #expect(HomeReplyHistory.required(english, users: users) == [0, 1, 2])
                #expect(HomeReplyHistory.required(english, users: users, positions: [0, 2, 3, 4]) == nil)
            }
        }
    }

    @Test func distinguishAnAttachedQuestionFromARequestForAnOldValue() {
        for (question, first, aside, change, related) in [
            (english, "I have not decided the quantity for the copper basket.", " How should I describe it?",
             " Could you replace it with the earlier quantity?", "My sister built the copper basket."),
            (chinese, "红铜提篮的数量尚未确定。", "该怎么描述它？",
             "能把它改成刚才的数量吗？", "红铜提篮和柳条篮都在仓库。")
        ] {
            for extra in ["", rows] {
                for suffix in ["", aside] {
                    let history = [first + suffix + extra, related, "A separate report.", "Discuss tides."]
                    #expect(HomeReplyHistory.required(question, users: history) == [0, 1])
                    #expect(HomeReplyHistory.required(question, users: [history[0]], positions: [3]) == [0])
                }
                #expect(HomeReplyHistory.required(question, users: [first + change + extra]) == nil)
            }
        }
    }

    @Test func aLocallyResolvedAssignmentCarriesItsOwnerToAnAttachedQuestionOnly() {
        for (question, first, value, followUp) in [
            (english, "I inventoried the copper basket.", "Its quantity is 43.", "How should I describe it?"),
            (chinese, "我清点了红铜提篮。", "它的数量是43。", "怎么描述它？")
        ] {
            for extra in ["", rows] {
                let record = [first, value, followUp].joined(separator: "\n")
                #expect(HomeReplyHistory.required(question, users: [record + extra]) == [0])
                let interrupted = [first, "Flowers arrived.", value, followUp].joined(separator: "\n")
                #expect(HomeReplyHistory.required(question, users: [interrupted + extra]) == nil)
            }
        }
    }

    @Test func aRelativeClauseIsNotTheObjectOfAnEdit() {
        let records = ["The copper basket that faces east has quantity 32.", "The lamps need glass.",
                       "The copper basket goes outside.", "Glass will arrive soon.", "List some colors."]
        #expect(HomeReplyHistory.required(english, users: records) == [0, 2])
        #expect(HomeReplyHistory.required(english, users: ["For the copper basket use that quantity."]) == nil)
    }

    @Test func anAttachedQuestionKeepsTheOnlyMatchingShipmentTable() {
        let question = "What quantity did I give for Marigold after matching the shipment?"
        let rest = ["The Marigold parcel belongs to the shipment.", "Notes" + rows,
                    "shipment | crates | 37" + rows, "Stationery" + rows, "Kitchen" + rows]
        for suffix in ["", " Could you describe it?"] {
            let valid = ["I packed 37 units for Marigold." + suffix] + rest
            #expect(HomeReplyHistory.required(question, users: valid) == [0, 1, 3])
            let missing = ["Use that quantity for Marigold." + suffix] + rest
            let refusal = HomeReplyHistory.assess(question, users: missing)
            #expect(refusal.missing == .missingPredecessor && refusal.position == 0)
        }
    }

    @Test func aHeadingLimitCannotEraseAnExplicitDependencyOrARelevantCell() {
        for (question, dependent, cell) in [
            (english, "Use that quantity for the copper basket.", "copper basket | same as above"),
            (chinese, "红铜提篮沿用刚才的数量。", "红铜提篮 | 沿用上面的数量")
        ] {
            for source in [dependent, cell] {
                for headings in ["", "\nWool\nSilk\nClay", "\nWool\nSilk\nClay\nGlass"] {
                    #expect(HomeReplyHistory.required(question, users: [source + headings + rows]) == nil)
                }
            }
        }
    }

    @Test func anExplicitAssignmentOrStatusCanBindItsOwnSubject() {
        for (question, facts) in [
            (english, ["This copper basket has quantity 26.", "I have a copper basket and its quantity is 26.",
                       "The quantity of this copper basket is not confirmed.",
                       "My earlier count for the copper basket was 26.",
                       "The copper basket quantity is 26. Those bottles cost 58."]),
            (chinese, ["这个红铜提篮的数量是26。", "红铜提篮摆在左边，它的数量为26。",
                       "这个红铜提篮的数量还没有确定。", "刚才给红铜提篮登记的数量是26。",
                       "红铜提篮的数量为26。刚才的玻璃瓶花了58元。"])
        ] {
            for fact in facts {
                for history in [fact, fact + rows] {
                    #expect(HomeReplyHistory.required(question, users: [history]) == [0], "\(fact)")
                }
            }
        }
    }

    @Test func rowsDoNotAuthorizeAReferenceOrEraseItsDependency() {
        for (question, premise, changes) in [
            (english, "The quantity is 26.", [
                "Use that quantity for the copper basket.",
                "The quantity of this copper basket is the same as before.",
                "The copper basket quantity is 26 if they accept the earlier terms.",
                "This copper basket has quantity 26. Withdraw that change.",
                "The copper basket is here. Its quantity is 26. Adopt the previous count instead."]),
            (chinese, "数量是26。", [
                "红铜提篮采用那一个数量。", "这个红铜提篮的数量跟上面一样。",
                "其他条件不变，红铜提篮的数量为26。", "这个红铜提篮的数量为26。撤回刚才的修改。",
                "红铜提篮在左边，它的数量是26。改成上面的数量。"])
        ] {
            for change in changes {
                for history in [change, change + rows] {
                    let first = HomeReplyHistory.assess(question, users: [history])
                    #expect(first.required == nil && first.missing == .missingPredecessor, "\(change)")
                    let gap = HomeReplyHistory.assess(question, users: [premise, history], positions: [1, 3])
                    #expect(gap.missing == .missingPredecessor && gap.position == 3)
                    #expect(HomeReplyHistory.required(question, users: [premise, history]) == [0, 1])
                }
            }
        }
    }

    @Test func unrelatedDemonstrativeDoesNotMakeTheCorrectionRelative() {
        let rows = Array(repeating: "1 | 2 | 3", count: 10).joined(separator: "\n")
        for (question, fact, aside) in [
            ("What price did I give the reed flute?", "Correction: the reed flute costs 35.", "These gloves are dry."),
            ("我之前说的竹笛价格是多少？", "更正：竹笛价格为35元。", "刚才的手套已干。")
        ] {
            for separator in [" ", "\n" + rows + "\n"] {
                for opening in [fact + separator + aside, aside + separator + fact] {
                    #expect(HomeReplyHistory.required(question, users: [opening]) == [0])
                }
            }
        }
    }

    @Test func anExplicitlyUnsettledValueIsEvidenceNotALostReference() {
        for (question, fact, aside) in [
            ("What price did I give the reed flute?", "Correction: the reed flute price is still undecided.", "These gloves are dry."),
            ("我之前说的竹笛价格是多少？", "更正：竹笛价格尚未决定。", "刚才的手套已干。")
        ] {
            for history in [[fact], [fact + "\n" + aside], [aside, fact]] {
                let assessment = HomeReplyHistory.assess(question, users: history)
                #expect(assessment.missing == nil && assessment.required?.contains(history.count - 1) == true)
            }
        }
    }

    @Test func aRealDependencySurvivesAnIndependentSentenceAndRequiresOriginalAdjacency() {
        for (question, prior, change) in [
            ("What price did I give the reed flute?", "The price is 35.",
             "These gloves are dry.\nCorrection: use the earlier price for the reed flute."),
            ("我之前说的竹笛价格是多少？", "价格为35元。",
             "更正：竹笛沿用刚才的价格。\n刚才的手套已干。")
        ] {
            #expect(HomeReplyHistory.required(question, users: [prior, change]) == [0, 1])
            for (users, positions) in [([change], [0]), ([prior, change], [0, 3])] {
                var evidence = HomeHistoryEvidence(question, users: users, order: positions, incomplete: false)
                let required = evidence.required()
                #expect(required == nil)
                #expect(evidence.missing == .missingPredecessor)
                #expect(evidence.missingPosition == positions.last)
            }
        }
    }
}
