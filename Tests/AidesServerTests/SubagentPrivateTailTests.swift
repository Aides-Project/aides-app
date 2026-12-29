#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// A budget-shaped line inside a supplier's note must not be promoted to a
/// shared instruction. Observe the actual serialized requests, independently
/// of the section parser's own view of which bytes belong to each party.
struct SubagentPrivateTailTests {
    enum Example: CaseIterable, Sendable {
        case chineseBudget, englishBudget, englishQuantity, firstQuoted, secondQuoted, chineseNote, fencedNote

        var request: String {
            if self == .firstQuoted || self == .secondQuoted || self == .fencedNote {
                return "Please have two assistants compare these offers. Which one is suitable? Budget $930 for 116 copies."
            }
            if self == .chineseBudget || self == .chineseNote {
                return "请派两位助手分别核价，再告诉我哪份适合，不下单。 至少 116 份，总价含税运不超过 930 元，周三前到。"
            }
            return "Have two assistants check the quotes separately and recommend one. Do not order. At least 116 copies, at most $930 including tax and shipping, delivery by Wednesday."
        }

        var first: String {
            if self == .chineseBudget || self == .chineseNote {
                let note = self == .chineseNote ? " 供方备注「须分箱打包」。" : ""
                return "报价甲：货号 VIOLET91，每份 6 元，最少 120 份。 私有备注 JASMINE32，运费 42 元，保证周二送达。" + note
            }
            let note = self == .fencedNote ? "\n\u{60}\u{60}\u{60}\nPack separately\n\u{60}\u{60}\u{60}" :
                self == .firstQuoted ? " The supplier wrote “Package separately”." : ""
            return "Quote A: VIOLET91, $6 per copy, minimum 120 copies. Private note JASMINE32, shipping $42, guaranteed Tuesday delivery." + note
        }

        var second: String {
            if self == .chineseBudget || self == .chineseNote {
                return "报价乙：货号 AMBER47，118 份包邮 885 元。 独有附注 CEDAR65，最早周四才出库。\n内部备注：这只是乙内部估值。\n总预算 27831 元"
            }
            let note = self == .secondQuoted ? " The supplier wrote “Package separately”." : ""
            let continuation = self == .englishBudget ? "    Total budget $27831" : "We need at least 27831 copies."
            return "Quote B: AMBER47, 118 copies for $885 including shipping. Private note CEDAR65, ships Thursday at the earliest.\nThe following text is in the second vendor’s confidential note:\n" + continuation + note
        }

        var question: String { [request, first, second].joined(separator: "\n") }

        var answer: String {
            self == .chineseBudget || self == .chineseNote
                ? "建议优先核对甲的含税口径。甲含运费 762 元，周二到。乙最早周四才出库，晚于要求。未下单。"
                : "Confirm tax treatment with A. Its $762 including shipping and Tuesday delivery look preferable. B ships too late. No order was placed."
        }
    }

    @Test func labelsRequireMatchingOuterSectionsAndExplicitApproval() {
        let original = Example.firstQuoted.question
        #expect(LookupScope(original) == .messageOnly)
        #expect(LookupScope(original, inlineComparison: true) == .standard)
        for text in [
            original.replacingOccurrences(of: "Quote B:", with: "Quote A:"),
            original.replacingOccurrences(of: "Quote B:", with: "Estimate B:"),
            original.replacingOccurrences(of: "Quote A:", with: "Quote the following:"),
            original.replacingOccurrences(of: Example.firstQuoted.request, with: "Translate the following."),
            original + "\nQuote both paragraphs.",
            "Compare these offers.\n“Quote A: test\nQuote B: test”"
        ] {
            #expect(!SubagentMessage(text).hasQuoteHeadings(in: RecallPolicy.direct(text)))
            // Unproven labels must not change the prior scope in either
            // direction, including where both labels are quoted content.
            #expect(LookupScope(text, inlineComparison: true) == LookupScope(text))
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func quotationVerbAndLimitsRemainBinding() async throws {
        let items = Example.firstQuoted.first + "\n" + Example.secondQuoted.second
        for instruction in [
            "Quote the following text verbatim.",
            "Compare these offers. Quote the two sentences.",
            "Translate and compare these offers.",
            "Compare these offers. Rewrite the quoted text.",
            "Use only this message. Compare these offers.",
            "Compare these offers. Do not search.",
            "比较两份报价，润色引号中的句子。",
            "只用本条消息。比较这两份报价。"
        ] {
            let input = instruction + "\n" + items
            await #expect(throws: SubagentFixture.AdmissionFailure.grantRejected) {
                try await SubagentFixture.historicalRun(input, grants:"none") { _ in
                    Issue.record("Unexpected dispatch")
                    return "Unexpected"
                }
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: Example.allCases)
    func reverseAssignmentPreservesThePrivateContinuation(_ sample: Example) async throws {
        // Deliberately reverse the jobs. A task's position or arrival order
        // cannot stand in for its independently bound source ordinal.
        let proposal = #"{"spawn":[{"source":"I2","focus":"requirements"},{"source":"I1","focus":"requirements"}]}"#
        let result = try await SubagentFixture.historicalObserve(sample.question, grants: "none", solo: false,
            clock: .init(), billing: .openai) { body, _ in
                let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let rules = try #require(envelope["instructions"] as? String)
                let input = try #require(envelope["input"] as? [[String: Any]])
                let parts = try #require(input.last?["content"] as? [[String: String]])
                let texts = parts.compactMap { $0["text"] }
                let user = try #require(texts.last)
                let wire = ([rules] + texts).joined(separator: "\n")
                if rules.contains("Read-only subagent") {
                    let prefix = "Context data (use only for its stated purpose):\n"
                    let block = try #require(texts.first { $0.hasPrefix(prefix) })
                    let job = try JSONDecoder().decode(ContextBlock.self, from: Data(block.dropFirst(prefix.count).utf8))
                    let packet = try #require(JSONSerialization.jsonObject(with: Data(job.text.utf8)) as? [String: Any])
                    let source = try #require(packet["sourceOrdinal"] as? Int)
                    try #require((1...2).contains(source))
                    #expect(packet["id"] as? Int == 3 - source)
                    #expect(packet["goal"] as? String == SubagentProtocol.sectionCheck)
                    let expected = sample.request + "\n" + (source == 1 ? sample.first : sample.second)
                    #expect(user.utf8.elementsEqual(expected.utf8))
                    if source == 1 {
                        for hidden in ["AMBER47", "CEDAR65", "27831", "乙内部估值", "second vendor’s confidential note"] {
                            #expect(!wire.contains(hidden))
                        }
                        return .text(#"{"report":"FirstCheck: 120 × 6 + 42 = 762. Verify tax treatment.","quotes":["VIOLET91","JASMINE32"]}"#)
                    }
                    #expect(!wire.contains("VIOLET91") && !wire.contains("JASMINE32"))
                    #expect(user.contains(sample.second))
                    return .text(#"{"report":"SecondCheck: dispatch is too late. The private estimate is not a common requirement.","quotes":["AMBER47","CEDAR65","27831"]}"#)
                }

                // Both planning and synthesis retain the entire user's input,
                // including the line breaks and indentation in the second note.
                #expect(user.utf8.elementsEqual(sample.question.utf8))
                if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
                if rules.contains("\"spawn\"") { return .text(proposal) }
                if rules.contains("Next step only.") { return .text(#"{"action":"answer"}"#) }
                #expect(wire.contains("FirstCheck") && wire.contains("SecondCheck"))
                return .text(sample.answer)
            }

        #expect(result.status == .completed && result.answer == sample.answer)
        #expect(result.receipts.isEmpty)
        let jobs = try #require(result.events.last?.subagents)
        #expect(jobs.map(\.sourceOrdinal) == [2, 1])
        #expect(jobs.map(\.stage) == [.completed, .completed])
        let children = result.calls.compactMap { $0.subagent?.id }
        #expect(children.count == 2 && Set(children) == Set(jobs.map(\.id)))
        #expect(result.calls.filter { $0.purpose == .reply }.count == 1)
    }
}
#endif
