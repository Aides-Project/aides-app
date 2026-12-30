import AidesCore
@testable import AidesServer
import Testing

struct HomeSubagentDeclineTests {
    @Test func textCannotSupplyAComparisonGrant() {
        for text in ["Never delegate.", "Ask another agent for help.", "分别核对两份说明。", "请翻译「不要分工」。"] {
            #expect(HomeResearchReader.accepts(text))
        }
        #expect(HomeLegacyComparison.permits(nil, delivery: nil))
        #expect(!HomeLegacyComparison.permits(.v2, delivery: nil))
        #expect(!HomeLegacyComparison.permits(.v1, delivery: nil))
    }

    @Test func contentAndLengthLimitsApplyBeforeAReview() {
        #expect(!HomeResearchReader.accepts("  \n"))
        #expect(!HomeResearchReader.accepts(String(repeating: "中", count: 1_366)))
        #expect(HomeResearchReader.accepts(String(repeating: "中", count: 1_365)))
        #expect(!HomeResearchReader.accepts("Authorization: Bearer abcdefgh0123456789abcdefghijkl"))
    }
}
