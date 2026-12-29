#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ComparisonGuidanceTests {
    @Test func sourceWordsCannotTurnAnOrdinaryDraftIntoAComparison() {
        let evidence = "\n方案甲：比较配送时间，送货费 80 元。\n方案乙：Which option costs less? 60 元。"
        #expect(ComparisonGuidance.requested(in: "比较两份报价，哪家符合要求？" + evidence))
        #expect(ComparisonGuidance.requested(in: "Which offer will work?" + evidence))
        for other in ["", "请照录这两段。", "原样引用以下两份，不要比较。", "翻译「比较两种方案」。",
                      "Translate the two offers.", "Copy the comparison verbatim.",
                      "请按条列出两个价格。", "Do not compare. Return both titles."] {
            #expect(!ComparisonGuidance.requested(in: other + evidence))
        }
        #expect(!ComparisonGuidance.requested(in: "Which option costs less?"))
    }

    enum Request: CaseIterable, Sendable {
        case single, decide, copy, translate, format

        var question: String {
            let lead: String
            switch self {
            case .single: return "What is the shipping cost for six crates at $12 each?"
            case .decide: lead = "Which carrier supports cold transit for six crates?"
            case .copy: lead = "请只照录下方两份文字，不要比较。"
            case .translate: lead = "Translate both quotes into French."
            case .format: lead = "Return the carrier names in a JSON array."
            }
            return """
            \(lead)
            Quote A: Ash freight, six crates at $12 each, total $72.
            Quote B: Elm freight, six crates at $16 each, total $96.
            """
        }
    }

    @Test(arguments: Request.allCases)
    func ordinaryDirectAnswer(_ request: Request) async throws {
        let question = request.question
        let result = try await SubagentFixture.observe(question, grants: "none", solo: true, clock: .init(),
            billing: .openai, noLookup: true) { data, _ in
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(fields["instructions"] as? String)
            #expect(rules.contains(ComparisonGuidance.answer) == (request == .decide))
            #expect(!rules.contains("Read-only subagent"))
            #expect(fields["max_output_tokens"] as? Int == ContextPurpose.reply.outputLimit)
            let input = try #require(fields["input"] as? [[String: Any]])
            let content = try #require(input.first?["content"])
            let text = content as? String ?? (content as? [[String: String]])?.compactMap { $0["text"] }.joined()
            #expect(text?.contains(question) == true)
            return .text("Reviewed.")
        }
        #expect(result.status == .completed)
        #expect(result.receipts.isEmpty)
        #expect(result.calls.map(\.purpose) == [.reply])
    }
}
#endif
