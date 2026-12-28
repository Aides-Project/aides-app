import Testing
@testable import AidesServer

struct HomePredecessorScopeTests {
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
