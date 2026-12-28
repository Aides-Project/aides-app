import Testing
@testable import AidesServer

struct HomePredecessorScopeTests {
    private let rows = (1...20).map { "\n\($0) | earlier | 上面 | 950" }.joined()
    private let english = "What quantity did I give the copper basket?"
    private let chinese = "我之前说的红铜提篮的数量是多少？"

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
