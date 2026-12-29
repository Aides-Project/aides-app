#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

struct SubagentFooterTests {
    enum Language: CaseIterable, Sendable {
        case chinese, english

        var prompt: String {
            switch self {
            case .chinese: "请派两位助手分别核价，再给出建议，不要下单。"
            case .english: "Have two assistants check the quotes independently, then recommend one. Do not order."
            }
        }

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
        // Identical row counts cannot prove that the second supplier's
        // note ended. The same request is separable with a shared preamble.
        #expect(!SubagentMessage(text).canProject)
        let reordered = [language.prompt, language.footer, offers[0], first, offers[1], second]
        let input = SubagentMessage(reordered.joined(separator: "\n"))
        let a = try input.project(source: "I1")
        let b = try input.project(source: "I2")
        #expect(a.contains(first) && !a.contains("783") && !a.contains("777"))
        #expect(b.contains(second) && !b.contains("412"))
        #expect(a.contains(language.footer) && b.contains(language.footer))
        #expect(try input.project(source: nil) == language.prompt + "\n" + language.footer)
    }

    @Test func missingBoundariesNeverPromotePrivateContinuation() throws {
        let title = Language.english
        let prefix = ([title.prompt] + title.offers).joined(separator: "\n")
        for ending in ["Extra rider:\n" + title.footer, title.footer + " Internal contact Quinn.",
                       "A note says “\n" + title.footer + "\n”", title.footer + "\nPrivate code: H89",
                       title.footer + "\n" + title.footer] {
            let input = SubagentMessage(prefix + "\n" + ending)
            #expect(!input.canProject)
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try input.project(source: "I1") }
        }
        for ending in ["Private note: " + title.footer, "共同要求：内部标识 Q991", "> " + title.footer] {
            let input = SubagentMessage(prefix + "\n" + ending)
            if input.canProject {
                let first = try input.project(source: "I1")
                #expect(!first.contains("930") && !first.contains("Q991"))
                #expect(try input.project(source: "I2").contains(ending))
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func exclusiveSuffixCannotGoToTheParentEither() async throws {
        let question = Language.chinese.question(.shared) + "。仅乙方能看到内部代号 H89。"
        await #expect(throws: SubagentFixture.AdmissionFailure.notAdmitted) {
            try await SubagentFixture.historicalObserve(question, grants: "none", solo: false, clock: .init(),
                                               verifyRefusal: TurnOmission.audienceNotice) { _, _ in
                Issue.record("The parent would see a note reserved for one recipient.")
                return .text("Unexpected dispatch.")
            }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func ambiguousSuffixKeepsTheParentAndDisclosesNoChecks() async throws {
        let question = Language.chinese.question(.shared) + "。另有内部代号 H89。"
        let result = try await SubagentFixture.historicalRun(question, grants: "none") { data in
            let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(envelope["instructions"] as? String)
            #expect(!rules.contains("\"spawn\"") && rules.contains("No independent checks are available."))
            #expect(rules.contains("putting shared requirements before"))
            return "未能独立分工。请将共同条件放在分开标注的两份材料前。"
        }
        #expect(result.calls.count == 1 && result.calls.first?.purpose == .reply)
        #expect(result.events.last?.subagents == nil)
    }

    @Test(arguments: Language.allCases, Footer.allCases)
    func onlyAnIndependentFooterIsCommon(_ language: Language, _ mode: Footer) throws {
        let message = SubagentMessage(language.question(mode))
        if mode != .shared {
            // Refusing to split an ambiguous suffix is safe too.
            guard !message.menu.isEmpty else { return }
            for source: String? in ["I1", nil] {
                guard let text = try? message.project(source: source) else { continue }
                for term in language.footerTerms { #expect(!text.contains(term)) }
            }
            return
        }
        let common = try message.project(source: nil)
        #expect(common.contains(language.prompt) && common.contains(language.footer))
        for n in 0...1 {
            let id = "I\(n + 1)"
            let quotes = try message.quoteSources(id)
            #expect(quotes.contains { $0.0 == "message" && $0.1.contains(language.footer) })
            #expect(quotes.contains { $0.0 == id && $0.1.contains(language.offers[n]) })
            #expect(!quotes.contains { $0.0 == id && $0.1.contains(language.footer) })
            for term in language.privateTerms[n] { #expect(!common.contains(term)) }
        }
    }

    @Test(.enabled(if: RealComponentFixture.enabled), arguments: Language.allCases, Footer.allCases)
    func actualBodiesRespectFooterOwnership(_ language: Language, _ mode: Footer) async throws {
        let question = language.question(mode)
        let proposal = #"{"spawn":[{"source":"I1","focus":"requirements"},{"source":"I2","focus":"requirements"}]}"#
        let result = try await SubagentFixture.historicalObserve(question, grants: "none", solo: false,
            clock: .init(), billing: .openai) { body, _ in
                let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let rules = try #require(envelope["instructions"] as? String)
                if rules.contains("Read-only subagent") {
                    // Use the host's assignment to identify the recipient,
                    // independently of which supplier's data reached the wire.
                    let input = try #require(envelope["input"] as? [[String: Any]])
                    let blocks = try #require(input.last?["content"] as? [[String: String]])
                    let texts = blocks.compactMap { $0["text"] }
                    let prefix = "Context data (use only for its stated purpose):\n"
                    let data = try #require(texts.first { $0.hasPrefix(prefix) })
                    let job = try JSONDecoder().decode(ContextBlock.self, from: Data(data.dropFirst(prefix.count).utf8))
                    let packet = try #require(JSONSerialization.jsonObject(with: Data(job.text.utf8)) as? [String: Any])
                    let ordinal = try #require(packet["sourceOrdinal"] as? Int)
                    try #require((1...2).contains(ordinal))
                    #expect(packet["goal"] as? String == SubagentProtocol.sectionCheck)
                    let n = ordinal - 1
                    let user = try #require(texts.last)
                    let wire = ([rules] + texts).joined(separator: "\n")
                    #expect(user.contains(language.prompt))
                    #expect(user.contains(language.offers[n]))
                    for term in language.privateTerms[1 - n] { #expect(!wire.contains(term)) }
                    if mode == .shared {
                        #expect(user.contains(language.footer))
                    } else if ordinal == 1 {
                        for term in language.footerTerms { #expect(!wire.contains(term)) }
                    }
                    return .text(language.reports[n])
                }
                if rules.contains("Subagent coordinator") { return .text(#"{"action":"wait"}"#) }
                if rules.contains("\"spawn\"") { return .text(proposal) }
                if rules.contains("Next step only.") { return .text(#"{"action":"answer"}"#) }
                if mode != .shared { return .text("Please clarify the shared constraints.") }
                let wire = String(decoding: body, as: UTF8.self)
                #expect(wire.contains("908") && wire.contains("937.75"))
                return .text(language == .chinese ? "建议方案甲，含税运 908 元，周二到。未下单。" :
                    "Alder meets the constraints at $908 delivered on Tuesday. No order was placed.")
            }
        #expect(result.receipts.isEmpty)
        let dispatched = result.calls.compactMap { $0.subagent?.id }
        if mode != .shared && dispatched.isEmpty { return }
        #expect(result.status == .completed)
        let jobs = try #require(result.events.last?.subagents)
        #expect(jobs.map(\.sourceOrdinal) == [1, 2])
        #expect(jobs.map(\.stage) == [.completed, .completed])
        #expect(dispatched.count == 2 && Set(dispatched) == Set(jobs.map(\.id)))
    }
}
#endif
