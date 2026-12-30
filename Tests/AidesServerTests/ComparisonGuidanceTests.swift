#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ComparisonGuidanceTests {
    @Test func onlyMarkedPairsOfferAReviewAndNeverSelectConditions() throws {
        let evidence = "\n方案甲：比较配送时间，送货费 80 元。\n方案乙：Which option costs less? 60 元。"
        for other in ["比较两份报价，哪家符合要求？", "Which offer will work?", "", "请照录这两段。", "原样引用以下两份，不要比较。", "翻译「比较两种方案」。",
                      "Translate the two offers.", "Copy the comparison verbatim.",
                      "请按条列出两个价格。", "Do not compare. Return both titles."] {
            #expect(ComparisonLayout.permitsWholeReview(other + evidence))
            #expect(ComparisonDraft.inline(other + evidence) == nil)
            let marked = other + "\nI1: 比较配送时间，送货费 80 元。\nI2: Which option costs less? 60 元。"
            #expect(!ComparisonLayout.permitsWholeReview(marked))
            let draft = try #require(ComparisonDraft.inline(marked))
            #expect(draft.originals.count == 2 && draft.choices.allSatisfy { $0 == nil })
            if !other.isEmpty { #expect(draft.delivery == nil) }
        }
        #expect(ComparisonLayout.permitsWholeReview("Which option costs less?"))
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

    // Both packages have a current Area list grant. Solo permits discovery,
    // never delegation. Stop at the menu before checking the final answer.
    private static func ordinaryResponse(_ data: Data, question: String, stream: Bool,
                                         messageOnly: Bool = false) throws -> SubagentAPI.Reply {
        let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rules = try #require(fields["instructions"] as? String)
        #expect(!rules.contains(ComparisonGuidance.answer) && !rules.contains(ComparisonGuidance.briefAnswer))
        #expect(!rules.contains("Read-only subagent") && !rules.contains("\"spawn\""))
        let lookup = Flagship.Frame.isLookup(rules)
        if !stream {
            let purpose: ContextPurpose = lookup ? .lookup : .reply
            #expect(fields["max_output_tokens"] as? Int == purpose.outputLimit)
        }
        let input = try #require(fields["input"] as? [[String: Any]])
        try #require(input.count == 1 && input[0]["role"] as? String == "user")
        var wire = URLRequest(url: URL(fileURLWithPath: "/"))
        wire.httpBody = data
        let frame = try Flagship.Frame(wire, expectsStream: stream)
        let visible = String(decoding: data, as: UTF8.self)
        #expect(!visible.contains("Quartz") && !visible.contains("2027-04-01"))
        if messageOnly {
            #expect(!lookup && frame.blocks.isEmpty)
            #expect(input[0]["content"] as? String == question)
        } else {
            let parts = try #require(input[0]["content"] as? [[String: String]])
            #expect(parts.last == ["type": "input_text", "text": question])
            if lookup {
                #expect(frame.blocks.allSatisfy { $0.kind == .progress })
                #expect(frame.blocks.filter { $0.citation == "device" }.count == 1)
                let packages = RealComponentFixture.Package.allCases
                #expect(frame.reads.count == packages.count)
                for package in packages {
                    #expect(frame.reads.contains { $0.name.contains(package.label) })
                }
                return .text(#"{"action":"answer"}"#)
            }
            #expect(frame.blocks.map(\.citation) == ["device"] && frame.offers.isEmpty)
        }
        return .text("Reviewed.")
    }

    @Test(arguments: Request.allCases)
    func ordinaryDirectAnswer(_ request: Request) async throws {
        let question = request.question
        let result = try await SubagentFixture.observe(question, grants: "none", solo: true, clock: .init(),
            billing: .openai, noLookup: true) { data, _ in
            try Self.ordinaryResponse(data, question: question, stream: false)
        }
        #expect(result.status == .completed && result.answer == "Reviewed.")
        #expect(result.receipts.isEmpty && result.calls.allSatisfy { $0.subagent == nil })
        #expect(result.calls.map(\.purpose) == [.lookup, .reply])
    }

    @Test(arguments: [false, true], ["", "x"])
    func ordinaryReplyWindow(_ messageOnly: Bool, _ last: String) async throws {
        // Only an explicit message-only turn omits both discovery and device scope.
        let padding = messageOnly ? 333 : last.isEmpty ? 180 : 270
        let question = "Compare both totals.\nQuote A: 123 credits." +
            String(repeating: " abc", count: padding) + last + "\nQuote B: 127 credits."
        let result = try await SubagentFixture.observe(question, grants: "none", solo: true,
            clock: .init(), noLookup: true, subscriptionWindow: 4096, messageOnly: messageOnly) { data, _ in
            try Self.ordinaryResponse(data, question: question, stream: true, messageOnly: messageOnly)
        }
        #expect(result.status == .completed && result.answer == "Reviewed.")
        #expect(result.receipts.isEmpty && result.calls.allSatisfy { $0.subagent == nil })
        let expected: [ContextPurpose] = messageOnly ? [.reply] : [.lookup, .reply]
        #expect(result.calls.map(\.purpose) == expected)
    }

    @Test(arguments: [7705, 7706, 8200])
    func checkLimitBeforeEitherWorker(_ count: Int) async throws {
        // Keep identical UTF-8 costs while bounding the size of each prose clause.
        let sample = String(String(repeating: "合成校样文字。", count: 1200).prefix(count - 2))
        let originals = ["Quote A: 123 credits.「\(sample)」", "Quote B: 127 credits."]
        var draft = ComparisonDraft(question: "Compare both totals.", originals: originals, mode: .inline)
        draft.separateChecks = true
        draft.shareAll()
        let delivery = try #require(draft.delivery)
        let result = try await SubagentFixture.observe(delivery.question(for: .answer), grants: "none", solo: false,
            clock: .init(), delivery: delivery, subscriptionWindow: 32_768) { data, _ in
            #expect(count != 8200)
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(fields["instructions"] as? String)
            if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
            if rules.contains("Read-only subagent") {
                let first = rules.contains("original I1")
                #expect(rules.contains(ComparisonGuidance.check) == (!first || count == 7705))
                let input = try #require(fields["input"] as? [[String: String]])
                #expect(input.first?["content"] == delivery.question(for: first ? .first : .second))
                return .text(first ? #"{"report":"OK","quotes":["123"]}"# : #"{"report":"OK","quotes":["127"]}"#)
            }
            #expect(rules.contains("received 2 of 2"))
            return .text("Reviewed.")
        }
        if count == 8200 {
            #expect(result.calls.isEmpty && result.status == .failed)
        } else {
            #expect(result.status == .completed)
            #expect(result.calls.compactMap { $0.subagent?.id }.count == 2)
            #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
        }
    }

    enum InlineWindow: CaseIterable, Sendable {
        case shorter, boundary, threeQuotes, oneReport, noReports, oversized
    }

    /// On 332e4ac74 the last period took the compact answer from 1536 to 1537.
    @Test(arguments: InlineWindow.allCases)
    func inlineReplyWindow(_ sample: InlineWindow) async throws {
        let padding = String(repeating: " abc.", count: 22).dropLast(sample == .shorter ? 1 : 0)
        let extra = String(repeating: "x", count: sample == .oversized ? 2500 : sample == .threeQuotes ? 400 : 0)
        let originals = ["Quote A: 123 credits.\(padding)\(extra)", "Quote B: 127 credits."]
        var draft = ComparisonDraft(question: "Compare both totals.", originals: originals, mode: .inline)
        draft.separateChecks = true
        draft.choices = [.checksAndMain]
        let delivery = try #require(draft.delivery)
        let question = delivery.question(for: .answer)
        let usable = sample == .noReports ? 0 : sample == .oneReport ? 1 : 2
        let result = try await SubagentFixture.observe(question, grants: "none", solo: false,
            clock: .init(), delivery: delivery, subscriptionWindow: 4096) { data, _ in
            #expect(sample != .oversized)
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(fields["instructions"] as? String)
            if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
            let input = try #require(fields["input"] as? [[String: Any]])
            let content = try #require(input.first?["content"])
            let current = content as? String ?? (content as? [[String: String]])?.last?["text"]
            if rules.contains("Read-only subagent") {
                let first = rules.contains("original I1")
                #expect(current == delivery.question(for: first ? .first : .second))
                if sample == .threeQuotes {
                    return .text(first ? #"{"report":"OK","quotes":["123","credits","abc.x"]}"# :
                        #"{"report":"OK","quotes":["127","credits","s."]}"#)
                }
                if sample == .noReports || (sample == .oneReport && !first) {
                    return .text(#"{"report":"RejectedResult","quotes":["999"]}"#)
                }
                return .text(first ? #"{"report":"OK","quotes":["123"]}"# : #"{"report":"OK","quotes":["127"]}"#)
            }
            #expect(current == question)
            #expect(rules.contains("received \(usable) of 2 usable independent reports"))
            #expect(!String(decoding: data, as: UTF8.self).contains("RejectedResult"))
            var wire = URLRequest(url: URL(fileURLWithPath: "/"))
            wire.httpBody = data
            let blocks = try Flagship.Frame(wire).blocks
            let answer = ModelContext(applicationInstructions: rules, currentMessage: .init(role: .user, text: question))
                .including(blocks, localOnly: false, removalOrder: [])
            let cost = try ContextPurpose.estimatedCost(answer.reviewableText())
            #expect(cost <= 1536)
            if sample == .threeQuotes {
                let block = try #require(blocks.first)
                let entries = try #require(JSONSerialization.jsonObject(with: Data(block.text.utf8)) as? [[String: Any]])
                #expect(entries.count == 2)
                for entry in entries {
                    #expect((entry["quotedUTF8Ranges"] as? [[Int]])?.count == 3 && entry["result"] == nil)
                }
            }
            if sample == .shorter || sample == .boundary {
                #expect(blocks.count == 1 && blocks[0].text.contains("[9,12]"))
                if sample == .shorter {
                    #expect(cost == 1536)
                    #expect(rules.contains(ComparisonGuidance.answer))
                } else {
                    #expect(rules.contains(ComparisonGuidance.briefAnswer))
                }
            }
            return .text("Reviewed.")
        }
        #expect(result.snapshot.context.requests[result.taskID]?.contextLength == 4096)
        if sample == .oversized {
            #expect(result.calls.isEmpty)
            #expect(result.status != .completed && result.answer == nil)
            return
        }
        #expect(result.status == .completed)
        #expect(result.calls.compactMap { $0.subagent?.id }.count == 2)
        #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
        #expect(result.events.last?.subagents?.filter { $0.stage == .completed }.count == usable)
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
