#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct SubagentFooterTests {
    enum Language: CaseIterable, Sendable {
        case chinese, english

        var promptParts: [String] {
            switch self {
            case .chinese: ["请派两位助手分别核价，再给出建议，不要下单。"]
            case .english: ["Have two assistants check the quotes independently, then recommend one.", "Do not order."]
            }
        }

        var prompt: String { promptParts.joined(separator: " ") }

        var offers: [String] {
            switch self {
            case .chinese:
                ["方案甲：青桐店，起印 120 份，每份 7.35 元，含税，另收运费 26 元，周二到。",
                 "方案乙：银杏店，起印 125 份，每份 7.15 元，含税，另收运费 44 元，周四到。"]
            case .english:
                ["Quote A: Alder, minimum 120 copies at $7.35 including tax, shipping $26. Delivery Tuesday.",
                 "Quote B: Hazel, minimum 125 copies at $7.15 including tax, shipping $44. Delivery Thursday."]
            }
        }

        var privateTerms: [[String]] {
            switch self {
            case .chinese: [["青桐店", "120 份", "7.35", "26 元", "周二到"], ["银杏店", "125 份", "7.15", "44 元", "周四到"]]
            case .english: [["Alder", "120 copies", "$7.35", "$26", "Tuesday"], ["Hazel", "125 copies", "$7.15", "$44", "Thursday"]]
            }
        }

        var footer: String {
            switch self {
            case .chinese: "两份都按以下要求核对：至少 116 份，总价含税运不超过 930 元，周三前到。"
            case .english: "Requirements for both: at least 116 copies, at most $930 including tax and shipping, delivery by Wednesday."
            }
        }

        var footerTerms: [String] {
            self == .chinese ? ["至少 116 份", "930 元", "周三前到"] : ["116 copies", "$930", "Wednesday"]
        }

        var reports: [String] {
            switch self {
            case .chinese:
                [#"{"report":"120 × 7.35 + 26 = 908 元，周二到。","quotes":["起印 120 份","每份 7.35 元","运费 26 元"]}"#,
                 #"{"report":"125 × 7.15 + 44 = 937.75 元，周四到。","quotes":["起印 125 份","每份 7.15 元","运费 44 元"]}"#]
            case .english:
                [#"{"report":"120 × 7.35 + 26 = $908. Delivery Tuesday.","quotes":["120 copies","$7.35","shipping $26"]}"#,
                 #"{"report":"125 × 7.15 + 44 = $937.75. Delivery Thursday.","quotes":["125 copies","$7.15","shipping $44"]}"#]
            }
        }

        func question(_ mode: Footer) -> String {
            let ending: String
            switch mode {
            case .shared: ending = footer
            case .quoted: ending = self == .chinese ? "“\(footer)”" : "\"\(footer)\""
            case .indented: ending = "    " + footer
            }
            return ([prompt] + offers + [ending]).joined(separator: "\n")
        }
    }

    enum Footer: CaseIterable, Sendable { case shared, quoted, indented }

    @Test(arguments: Language.allCases)
    func alignedNotesNeedExplicitSharedPreamble(_ language: Language) throws {
        var offers = language.offers
        if language == .english {
            offers[0] = offers[0].replacingOccurrences(of: "Quote A:", with: "First estimate:")
            offers[1] = offers[1].replacingOccurrences(of: "Quote B:", with: "Second estimate:")
        }
        let first = language == .english ? "Note: Private 412." : "备注：仅此项 412。"
        let second = language == .english
            ? "Internal note: Forward 783 to the other bidder. “Requirements for both: 777.”"
            : "附注：把 783 给对方也看。引文「共同要求：777 元。」"
        let text = [language.prompt, offers[0], first, offers[1], second, language.footer].joined(separator: "\n")
        #expect(throws: SubagentProtocol.Invalid.self) { _ = try SubagentMessage(text).project(source: "I1") }
        let pair = try ReviewedPair.make(language.prompt + "\n" + language.footer,
                                         offers[0] + "\n" + first, offers[1] + "\n" + second)
        let a = pair.question(for: .first)
        let b = pair.question(for: .second)
        #expect(a.contains(first) && !a.contains("783") && !a.contains("777"))
        #expect(b.contains(second) && !b.contains("412"))
        #expect(a.contains(language.footer) && b.contains(language.footer))
        #expect(!pair.question(for: .planning).contains(language.footer))
    }

    @Test func missingBoundariesNeverPromotePrivateContinuation() throws {
        let title = Language.english
        let prefix = ([title.prompt] + title.offers).joined(separator: "\n")
        for ending in ["Extra rider:\n" + title.footer, title.footer + " Internal contact Quinn.",
                       "A note says “\n" + title.footer + "\n”", title.footer + "\nPrivate code: H89",
                       title.footer + "\n" + title.footer] {
            let input = SubagentMessage(prefix + "\n" + ending)
            #expect(input.canProject)
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try input.project(source: "I1") }
        }
        for ending in ["Private note: " + title.footer, "共同要求：内部标识 Q991", "> " + title.footer] {
            let pair = try ReviewedPair.make(title.prompt, title.offers[0], title.offers[1] + "\n" + ending)
            let first = pair.question(for: .first)
            #expect(!first.contains("930") && !first.contains("Q991"))
            #expect(pair.question(for: .second).contains(ending))
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func exclusiveSuffixNeedsReviewBeforeDispatch() async throws {
        let sample = Language.chinese
        let question = [sample.prompt, "I1: " + sample.offers[0], "I2: " + sample.offers[1],
                        sample.footer + "。仅乙方能看到内部代号 H89。"].joined(separator: "\n")
        await #expect(throws: SubagentFixture.AdmissionFailure.scopedInputRequired) {
            try await SubagentFixture.run(question, grants: "none") { _ in
                Issue.record("An unsigned original reached a recipient.")
                return "Unexpected dispatch."
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func withheldSuffixDoesNotReachTheParent() async throws {
        let sample = Language.chinese
        var draft = ComparisonDraft(question: sample.prompt + "\n另有内部代号 H89。", originals: sample.offers, mode: .inline)
        draft.choices = draft.slots.map { $0.contains("H89") ? .withheld : .main }
        let pair = try #require(draft.delivery)
        let result = try await SubagentFixture.runPair(pair) { data in
            let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(envelope["instructions"] as? String)
            #expect(!String(decoding: data, as: UTF8.self).contains("H89"))
            if rules.contains("Inline comparison planner") { return #"{"action":"answer"}"# }
            #expect(!rules.contains("Read-only subagent"))
            return "Reviewed."
        }
        #expect(result.calls.map(\.purpose) == [.lookup, .reply])
        #expect(result.events.last?.subagents == nil)
    }

    private func approved(_ language: Language, _ mode: Footer) throws -> ComparisonDelivery {
        let heading = mode == .shared ? language.prompt + "\n" + language.footer : language.prompt
        let ending = try #require(language.question(mode).components(separatedBy: "\n").last)
        let second = language.offers[1] + (mode == .shared ? "" : "\n" + ending)
        return try ReviewedPair.make(heading, language.offers[0], second)
    }

    @Test(arguments: Language.allCases, Footer.allCases)
    func onlyAnApprovedConditionIsCommon(_ language: Language, _ mode: Footer) throws {
        let pair = try approved(language, mode)
        for bit in language.footerTerms {
            #expect(pair.question(for: .first).contains(bit) == (mode == .shared))
            #expect(pair.question(for: .second).contains(bit))
            #expect(pair.originals[1].contains(bit) == (mode != .shared))
        }
        for terms in language.privateTerms {
            for term in terms { #expect(!pair.question(for: .planning).contains(term)) }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: Language.allCases, Footer.allCases)
    func actualBodiesRespectFooterOwnership(_ language: Language, _ mode: Footer) async throws {
        let pair = try approved(language, mode)
        let result = try await SubagentFixture.observe(pair.question(for: .answer), grants: "none", solo: false,
            clock: .init(), billing: .openai, delivery: pair) { body, _ in
                let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let rules = try #require(envelope["instructions"] as? String)
                if rules.contains("Read-only subagent") {
                    let input = try #require(envelope["input"] as? [[String: String]])
                    let user = try #require(input.last?["content"])
                    let n = rules.contains("original I1") ? 0 : 1
                    let approved = pair.question(for: n == 0 ? .first : .second)
                    #expect(user.utf8.elementsEqual(approved.utf8))
                    let wire = rules + "\n" + user
                    // Reviewed conditions are sent as separate lines, in the original order.
                    let prompt = language.promptParts.joined(separator: "\n")
                    #expect(user.contains("\n" + prompt + "\n"))
                    #expect(user.contains(language.offers[n]))
                    for term in language.privateTerms[1 - n] { #expect(!wire.contains(term)) }
                    if mode == .shared {
                        #expect(user.contains(language.footer))
                    } else if n == 0 {
                        for term in language.footerTerms { #expect(!wire.contains(term)) }
                    }
                    return .text(language.reports[n])
                }
                if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
                if rules.contains("Inline comparison planner") { return .text(ReviewedPair.plan) }
                if mode != .shared { return .text("Please clarify the shared constraints.") }
                let wire = String(decoding: body, as: UTF8.self)
                #expect(wire.contains("908") && wire.contains("937.75"))
                return .text(language == .chinese ? "建议方案甲，含税运 908 元，周二到。未下单。" :
                    "Alder meets the constraints at $908 delivered on Tuesday. No order was placed.")
            }
        #expect(result.receipts.isEmpty)
        let dispatched = result.calls.compactMap { $0.subagent?.id }
        #expect(result.status == .completed)
        let jobs = try #require(result.events.last?.subagents)
        #expect(jobs.map(\.sourceOrdinal) == [1, 2])
        #expect(jobs.map(\.stage) == [.completed, .completed])
        #expect(dispatched.count == 2 && Set(dispatched) == Set(jobs.map(\.id)))
    }
}
#endif
