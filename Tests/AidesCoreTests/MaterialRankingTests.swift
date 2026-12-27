import Testing
@testable import AidesCore

struct MaterialRankingTests {
    @Test func identifiersOutrankOrdinaryNumeralWords() throws {
        let result = try MaterialRanking.hits("找一下一个 EQ67", in:["找一下","一个","EQ67","Other"])
        #expect(result.first == 2)
    }
}
