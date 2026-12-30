import Foundation
import Testing
@testable import AidesCore

struct MaterialRankingTests {
    @Test func identifiersOutrankOrdinaryNumeralWords() throws {
        let result = try MaterialRanking.hits("找一下一个 EQ67", in:["找一下","一个","EQ67","Other"])
        #expect(result.first == 2)
    }

    @Test func searchIsLocalAndNeverSilentlyOverridesARange() throws {
        let lines = Data("Heading\nAlpha A91\nBeta B12".utf8)
        for kind: SelectedMaterial.Kind in [.pdf,.text,.subtitles] {
            for option in [MaterialOptions(query:"  "), .init(query:"A91",range:"1"),
                           .init(query:String(repeating:"x",count:801))] {
                #expect(throws:MaterialSelectionError.self) { try option.validate(for:kind) }
            }
        }
        #expect(throws:MaterialSelectionError.self) { try SelectedMaterial.lines(lines,.init(query:"D77")) }
        var result = try SelectedMaterial.lines(lines,.init(query:"A91 localOnlySearch"))
        let review = try result.finish(name:"synthetic.txt",bytes:lines)
        let wire = String(decoding:try AppJSON.encoder().encode(review.files),as:UTF8.self)
        #expect(wire.contains("A91") && !wire.contains("localOnlySearch"))
    }

    @Test func onlyDraftCostAffectsMaterialBudget() throws {
        let lines = Data("Heading\nAlpha A91\nBeta B12".utf8)
        for window in [16_384,32_768] {
            for draft in ["Just read line 3", "Skip line 2", "只看最后一行", String(repeating:"x",count:801)] {
                let options = MaterialOptions(query:"",range:"2",contextLength:window,
                                              draftCost:ContextPurpose.estimatedCost(draft))
                #expect(try SelectedMaterial.lines(lines,options).text == ["L2 · Alpha A91"])
            }
            let constrained = MaterialOptions(query:"",range:"2",contextLength:window,draftCost:window)
            #expect(throws:StorageError.self) { try constrained.previewBytes() }
        }
    }
}
