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

    /// A new term can change the choice (84 vs 90, originally 96 vs 90).
    /// It must never authenticate as a quotation from the tariff itself.
    @Test(arguments: [false, true])
    func supplementaryTermHasItsOwnProvenance(_ shareWithFirst: Bool) async throws {
        let change = "Juniper waives the return fee."
        let sources = ["Quote A: Juniper rental 84 plus 12 return fee.", "Quote B: Elm rental 90 total."]
        var draft = ComparisonDraft(question: "Compare the totals.\n\(change)\nCypress43.",
                                    originals: sources, mode: .inline)
        draft.separateChecks = true
        draft.choices = [.checksAndMain, shareWithFirst ? .firstAndMain : .main, .withheld]
        let delivery = try #require(draft.delivery)
        let result = try await SubagentFixture.observe(delivery.question(for: .answer), grants: "none",
            solo: false, clock: .init(), billing: .openai, delivery: delivery) { data, _ in
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(fields["instructions"] as? String)
            let wire = String(decoding: data, as: UTF8.self)
            #expect(!wire.contains("Cypress43") && !rules.contains(change))
            if rules.contains("Subagent coordinator") {
                #expect(!wire.contains(change) && !rules.contains(ComparisonGuidance.check))
                return .text(#"{"action":"wait"}"#)
            }
            if rules.contains("Read-only subagent") {
                let first = rules.contains("original I1")
                #expect(wire.contains(change) == (first && shareWithFirst))
                #expect(rules.contains(ComparisonGuidance.check))
                #expect(!rules.contains(ComparisonGuidance.recheck))
                if !first { return .text(#"{"report":"Elm total 90","quotes":["90 total"]}"#) }
                if shareWithFirst {
                    return .text(#"{"report":"ForgedAttribution","quotes":["Juniper waives the return fee."]}"#)
                }
                return .text(#"{"report":"OriginalTotal96","quotes":["84 plus 12 return fee"]}"#)
            }
            #expect(rules.contains(ComparisonGuidance.answer) && rules.contains(ComparisonGuidance.recheck))
            #expect(wire.contains(change) && wire.contains(sources[0]) && wire.contains(sources[1]))
            #expect(wire.contains("OriginalTotal96") == !shareWithFirst)
            #expect(!wire.contains("ForgedAttribution"))
            return .text("Reviewed.")
        }
        #expect(result.status == .completed)
        #expect(result.events.last?.subagents?.map(\.stage) == [shareWithFirst ? .failed : .completed, .completed])
        #expect(result.receipts.isEmpty)
    }
}
#endif
