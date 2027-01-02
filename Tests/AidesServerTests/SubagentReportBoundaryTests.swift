#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Synthetic parser and receipt checks. An exact match establishes the
/// origin of quoted bytes, not the correctness of a model's interpretation.
struct SubagentReportBoundaryTests {
    // The two approved originals from MLXContinuity.logs, in selection order.
    private static let first = "Monday dispatch Birch31 confirmed 67 seats."
    private static let second = "Tuesday revision Juniper59 replaces Monday's plan with 54 seats."
    private static let firstSource = [("R1", first)]
    private static let valid = #"{"report":"Confirmed 67","quotes":["Birch31 confirmed 67 seats."]}"#

    private struct Wire: Encodable {
        let report: String
        let quotes: [String]
    }

    private func encoded(_ quotes: [String], report: String = "Checked") throws -> String {
        try SubagentProtocol.json(Wire(report: report, quotes: quotes))
    }

    @Test(arguments: [false, true])
    func continuingReportsKeepTheWholeVerifiedFrameWithoutChangingSignedPairs(_ local: Bool) throws {
        let long = String(repeating: "中文", count: 400)
        let originals = [("R1", long), ("R2", Self.second)]
        let quotes = [long, "replaces", "Tuesday", "54 seats."]
        let raw = try encoded(quotes, report: long)
        #expect(raw.utf8.count > 4096)
        reject(raw, sources: originals, local: local)
        let report = try SubagentProtocol.report(raw, sources: originals, local: local, continuing: true)
        #expect(report.report == long && report.quotes.map(\.text) == quotes)
        #expect(report.quotes.map(\.citation) == ["R1", "R2", "R2", "R2"])
        #expect(SubagentProtocol.reportIssue(raw, sources: originals, local: local, continuing: true) == nil)
        for extra in ["not in source", "", quotes[0]] {
            let invalid = try encoded(quotes + [extra], report: long)
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.report(invalid, sources: originals, local: local, continuing: true)
            }
        }
        let jobs = (1...5).map { ["goal": long + String($0), "source": "message"] }
        let proposal = try SubagentProtocol.json(["spawn": jobs])
        #expect(throws: SubagentProtocol.Invalid.self) {
            _ = try SubagentProtocol.spawn(proposal, local: local)
        }
        let assigned = try #require(try SubagentProtocol.spawn(proposal, local: local, continuing: true))
        #expect(assigned.map(\.goal) == jobs.compactMap { $0["goal"] })
        #expect(!SubagentProtocol.invalidChoiceEnvelope(proposal))
    }

    private func reject(_ raw: String, sources: [(String, String)] = Self.firstSource, local: Bool) {
        #expect(throws: SubagentProtocol.Invalid.self) {
            _ = try SubagentProtocol.report(raw, sources: sources, local: local)
        }
        #expect(SubagentProtocol.reportIssue(raw, sources: sources, local: local) != nil)
    }

    @Test func malformedFeedbackRequiresARecognizableProposal() {
        for raw in ["", "nothing requested", #"{"note":"check"}"#, #"{"unknown":"#] {
            #expect(!SubagentProtocol.invalidChoiceEnvelope(raw))
        }
        for raw in [#"{"spawn":"#, #"{"check":"#, #"{"requests":"#, #"{"action":"#] {
            #expect(SubagentProtocol.invalidChoiceEnvelope(raw))
        }
    }

    @Test func malformedDocumentGoalFeedbackIsLimitedToThePublishedMap() {
        let keys = ["D1", "D2"]
        let nested = #"{"spawn":{"D1":{"source":"D1","goal":"X"},"D2":{"goal":"Y","handle":"ignored"}}}"#
        #expect(SubagentProtocol.invalidChoiceEnvelope(nested, documents: keys))
        #expect(!SubagentProtocol.invalidChoiceEnvelope(nested))
        #expect(!SubagentProtocol.invalidChoiceEnvelope(nested, documents: ["D1"]))
        #expect(throws: SubagentProtocol.Invalid.self) {
            _ = try SubagentProtocol.spawn(nested, local: true, continuing: true, documents: keys)
        }
        for raw in [
            #"{"spawn":{"D1":"X","D2":{"goal":"Y"}}}"#,
            #"{"spawn":{"D1":{"goal":"X"}},"action":"display"}"#,
            #"{"spawn":{"D1":{"goal":"X"}},"requests":[]}"#,
            #"{"spawn":{"D1":false}}"#, #"{"spawn":{"D1":" "}}"#, #"{"spawn":{}}"#
        ] {
            #expect(!SubagentProtocol.invalidChoiceEnvelope(raw, documents: keys))
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.spawn(raw, local: true, continuing: true, documents: keys)
            }
        }
    }

    @Test func optionalDisplayDoesNotImplyPermissionToChangeTheTeam() throws {
        let choice = #"{"action":"display"}"#
        guard case .display = try SubagentProtocol.instruction(choice, local: true, continuing: true, documentDisplay: true)
        else { Issue.record("Missing optional display"); return }
        for (local, continuing, menu) in [(false, true, true), (true, false, true), (true, true, false)] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.instruction(choice, local: local, continuing: continuing, documentDisplay: menu)
            }
        }
        for invalid in [#"{"action":"display","cancel":[1]}"#, #"{"action":"display","action":"wait"}"#,
                        #"{"action":"display","follow":[{"id":1,"goal":"update"}]}"#] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.instruction(invalid, local: true, continuing: true, documentDisplay: true)
            }
        }
    }

    @Test func apiWholeSetDoesNotEnableLocalShorthandOrConvertGoals() throws {
        let action = #"{"action":"check_each_document"}"#
        let menu = ["D1", "D2"]
        func proposal(_ body: String, _ sources: [String], live: Bool = true) throws -> [SubagentProtocol.Assignment]? {
            try SubagentProtocol.spawn(body, local: false, continuing: live, documents: sources, apiCheckEach: true)
        }
        let batch = try #require(try proposal(action, menu))
        #expect(batch.compactMap(\.source) == menu)
        #expect(batch.allSatisfy { $0.fixedGoal == .checkApprovedDocument && $0.read == nil })
        #expect(!SubagentProtocol.invalidChoiceEnvelope(action, checkEach: true))
        #expect(SubagentProtocol.invalidChoiceEnvelope(action, checkEach: false))
        #expect(throws: SubagentProtocol.Invalid.self) { _ = try proposal(action, menu, live: false) }
        #expect(throws: SubagentProtocol.Invalid.self) {
            _ = try SubagentProtocol.spawn(action, local: true, continuing: true, documents: menu, apiCheckEach: true)
        }
        for stale in [[], ["D2"], ["D1", "D1"], ["D1", "D3"], ["D2", "D1"]] {
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try proposal(action, stale) }
        }
        for mixed in [
            #"{"check":["D1"]}"#, #"{"spawn":{"D1":"Check this approved document"}}"#,
            #"{"action":"check_each_document","requests":[]}"#,
            #"{"action":"check_each_document","source":"D1"}"#,
            #"{"action":"check_each_document","spawn":[{"source":"D1","goal":"read"}]}"#,
            #"{"action":"answer","\u0061ction":"check_each_document"}"#, action + action
        ] {
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try proposal(mixed, menu) }
        }
        let custom = try #require(try proposal(#"{"spawn":[{"source":"D2","goal":"Check this approved document"}]}"#, menu))
        #expect(custom.count == 1 && custom.first?.source == "D2" && custom.first?.fixedGoal == nil)
        #expect(try proposal(#"{"action":"answer"}"#, menu) == nil)
    }

    @Test func checkEachRequiresAnIntactDisplayedSelectionAndAnExclusiveAction() throws {
        let command = #"{"action":"check_each_document"}"#
        let live = ["D1", "D2", "D3"]
        func decode(_ text: String, ids: [String], local: Bool = true, current: Bool = true,
                    shown: Bool = true) throws -> [SubagentProtocol.Assignment]? {
            try SubagentProtocol.spawn(text, local: local, continuing: current, documents: ids, checkEach: shown)
        }
        let all = try #require(try decode(command, ids: live))
        #expect(all.compactMap(\.source) == live)
        #expect(all.allSatisfy { $0.fixedGoal == .checkDocument && $0.read == nil })
        #expect(try decode(command, ids: ["D1"])?.count == 1)
        for ids in [[], ["D1", "D1"], ["D2"], ["D2", "D1"], ["D1", "D3"]] {
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try decode(command, ids: ids) }
        }
        #expect(throws: SubagentProtocol.Invalid.self) { _ = try decode(command, ids: live, shown: false) }
        #expect(throws: SubagentProtocol.Invalid.self) { _ = try decode(command, ids: live, local: false) }
        #expect(throws: SubagentProtocol.Invalid.self) { _ = try decode(command, ids: live, current: false) }
        for bad in [
            #"{"action":"check_each_document","check":["D1"]}"#,
            #"{"action":"check_each_document","spawn":{"D1":"read"}}"#,
            #"{"action":"check_each_document","requests":[]}"#,
            #"{"action":"check_each_document","goal":"copy"}"#,
            #"{"action":"answer","\u0061ction":"check_each_document"}"#, command + command
        ] {
            #expect(throws: SubagentProtocol.Invalid.self) { _ = try decode(bad, ids: live) }
        }
    }

    @Test func documentChecksRequireOneLiveApprovedSetOfSources() throws {
        let menu = ["D1", "D3", "D10"]
        let valid = #"{"check":["D10","D1"]}"#
        let jobs = try #require(try SubagentProtocol.spawn(valid, local: true, continuing: true, documents: menu))
        #expect(jobs.compactMap(\.source) == ["D1", "D10"])
        #expect(jobs.allSatisfy { $0.goal == "Check this document" && $0.read == nil })
        let single = try #require(try SubagentProtocol.spawn(#"{"check":["D3"]}"#, local: true,
                                                              continuing: true, documents: menu))
        #expect(single.count == 1 && single.first?.source == "D3")
        for (local, continuing, visible) in [(false, true, menu), (true, false, menu), (true, true, []),
                                            (true, true, ["D1"]), (true, true, ["D1","D1","D10"])] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.spawn(valid, local: local, continuing: continuing, documents: visible)
            }
        }
        #expect(try SubagentProtocol.spawn(#"{"action":"answer"}"#, local: true,
                                          continuing: true, documents: menu) == nil)
    }

    @Test func noPartialCheckFromMalformedOrMixedActions() throws {
        let sources = ["D1", "D3"]
        for raw in [
            #"{"check":[]}"#, #"{"check":null}"#, #"{"check":"D1"}"#,
            #"{"check":["D1","D1"]}"#, #"{"check":["D1","\u00441"]}"#,
            #"{"check":["D1","D2"]}"#, #"{"check":["D1","message"]}"#,
            #"{"check":["D1"," D3"]}"#, #"{"check":["D1",{"source":"D3","goal":"secret"}]}"#,
            #"{"check":["D1"],"check":["D3"]}"#, #"{"check":["D1"],"action":"display"}"#,
            #"{"check":["D1"],"requests":[]}"#, #"{"check":["D1"],"spawn":{"D3":"Read"}}"#,
            #"{"check":["D1"],"goal":"override"}"#, #"{"check":["D1"]} note"#,
            #"{"action":"check","check":["D1"]}"#, #"{"check":["D1"],"action":"answer"}"#
        ] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.spawn(raw, local: true, continuing: true, documents: sources)
            }
        }
        #expect(!SubagentProtocol.invalidChoiceEnvelope(#"{"check":["D1"],"action":"display"}"#, documents: sources))
    }

    @Test func keyedDocumentsAreScopedAndAtomic() throws {
        let selected = ["D1", "D3"]
        let valid = #"{"spawn":{"D3":"Read final total","D1":"Read original count"}}"#
        let jobs = try #require(try SubagentProtocol.spawn(valid, local: true, continuing: true, documents: selected))
        #expect(jobs.compactMap(\.source) == selected)
        #expect(jobs.map(\.goal) == ["Read original count", "Read final total"])
        for (local, continuing) in [(true, false), (false, true), (false, false)] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.spawn(valid, local: local, continuing: continuing, documents: selected)
            }
        }
        for bad in [
            #"{"spawn":{"D1":"X","D2":"not approved"}}"#,
            #"{"spawn":{"D1":"X","\u00441":"different"}}"#,
            #"{"spawn":{"D1":"X","D3":"  "}}"#,
            #"{"spawn":{"D1":"X","D3":false}}"#,
            #"{"spawn":{"D1":"X","D3":{"goal":"Y"}}}"#,
            #"{"spawn":{"D1":"X"},"action":"display"}"#,
            #"{"spawn":{"D1":"X"},"requests":[]}"#,
            #"{"spawn":[{"source":"D1","goal":"X","source":"D3","goal":"Y"}]}"#,
            #"{"spawn":{"message":"X"}}"#, #"{"spawn":{}}"#, valid + valid
        ] {
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.spawn(bad, local: true, continuing: true, documents: selected)
            }
        }
    }

    @Test func diagnosticAgreesWithTheStrictParserWithoutReturningSourceText() throws {
        let variants = [
            String(Self.valid.dropLast()),
            #"{"report":"ok","quotes":["67"],"quotes":["67"]}"#,
            #"{"report":"ok","quotes":["67"],"extra":true}"#,
            #"{"report":"ok","quotes":[67]}"#,
            try encoded([]), try encoded([""]), try encoded(["67", "67"]), try encoded(["Juniper59"]),
            try encoded([String(repeating: "字", count: 161)]),
            try encoded(["67"], report: String(repeating: "核", count: 481))
        ]
        let before = try SubagentProtocol.report(Self.valid, sources: Self.firstSource, local: true)
        #expect(SubagentProtocol.reportIssue(Self.valid, sources: Self.firstSource, local: true) == nil)
        var reasons = Set<String>()
        for variant in variants {
            reject(variant, local: true)
            let reason = try #require(SubagentProtocol.reportIssue(variant, sources: Self.firstSource, local: true))
            #expect(!reason.contains("Birch31") && !reason.contains("Juniper59"))
            reasons.insert(reason)
        }
        #expect(reasons.count == variants.count)
        #expect(try SubagentProtocol.report(Self.valid, sources: Self.firstSource, local: true) == before)
    }

    @Test func diagnosticSeparatesContainerDepthAndDecodedDuplicateKeys() {
        let cases = [
            ("[]", "objectType"), ("67", "objectType"),
            (#"{"report":"ok","quotes":["67"],"qu\u006ftes":["54"]}"#, "duplicateKey"),
            (#"{"re\u0070ort":"other","report":"ok","quotes":["67"]}"#, "duplicateKey"),
            // The outer object contributes one level. Five nested arrays
            // still reach the field parser. Six must fail before it runs.
            (#"{"report":"ok","quotes":[[[[["67"]]]]]}"#, "quoteType"),
            (#"{"report":"ok","quotes":[[[[[["67"]]]]]]}"#, "depth")
        ]
        for (body, expected) in cases {
            reject(body, local: true)
            #expect(SubagentProtocol.reportIssue(body, sources: Self.firstSource, local: true) == expected)
        }
    }

    @Test(arguments: [true, false])
    func onlyOneCompleteObjectWithTwoTypedFields(_ local: Bool) throws {
        let result = try SubagentProtocol.report(" \n" + Self.valid + "\r\n", sources: Self.firstSource, local: local)
        #expect(result.report == "Confirmed 67")
        #expect(result.quotes == [.init(citation: "R1", text: "Birch31 confirmed 67 seats.")])
        for raw in [
            "", "null", "[]", "[" + Self.valid + "]", Self.valid + Self.valid,
            "text " + Self.valid, Self.valid + "\nDone", "~~~json\n" + Self.valid + "\n~~~",
            String(Self.valid.dropLast()), #"{"quotes":["67"],"report":"ok",}"#,
            #"{"report":"ok","quotes":["67",]}"#, #"{"report":"ok","report":"ok","quotes":["67"]}"#,
            #"{"report":"ok","quotes":["67"],"qu\u006ftes":["67"]}"#,
            #"{"report":"ok","quotes":["67"],"source":"R1"}"#,
            #"{"report":"ok","quotes":["67"],"action":"answer"}"#,
            #"{"report":"ok"}"#, #"{"quotes":["67"]}"#, #"{"Report":"ok","quotes":["67"]}"#,
            #"{"report":null,"quotes":["67"]}"#, #"{"report":67,"quotes":["67"]}"#,
            #"{"report":true,"quotes":["67"]}"#, #"{"report":["ok"],"quotes":["67"]}"#,
            #"{"report":"ok","quotes":null}"#, #"{"report":"ok","quotes":"67"}"#,
            #"{"report":"ok","quotes":[67]}"#, #"{"report":"ok","quotes":["67",null]}"#,
            #"{"report":"ok","quotes":[{"citation":"R1","text":"67"}]}"#,
            #"{"report":"","quotes":["67"]}"#, #"{"report":"\r\n\t ","quotes":["67"]}"#,
            #"{"report":"ok\u0000","quotes":["67"]}"#, #"{"report":"ok","quotes":[]}"#,
            #"{"report":"ok","quotes":[""]}"#, #"{"report":"ok","quotes":[" "]}"#,
            #"{"report":"ok","quotes":["Monday","dispatch","67","seats"]}"#,
            #"{"report":"ok","quotes":["67","67"]}"#,
            #"{"report":"ok","quotes":["67","\u0036\u0037"]}"#
        ] {
            reject(raw, local: local)
        }
        reject(try encoded(["x\u{0}y"]), sources: [("R1", "x\u{0}y")], local: local)
    }

    @Test(arguments: [true, false])
    func escapedStringsAreDecodedOnceAndMatchedByUTF8(_ local: Bool) throws {
        let original = "选“甲”\r\n\"ledger\"\\a/b\t📘"
        let raw = #"{"report":"\u5df2\u6838","quotes":["选“\u7532”\r\n\"ledger\"\\a\/b\t\ud83d\udcd8"]}"#
        let parsed = try SubagentProtocol.report(raw, sources: [("R2", original)], local: local)
        #expect(parsed.report == "已核")
        let quote = try #require(parsed.quotes.first)
        #expect(quote.citation == "R2" && quote.text.utf8.elementsEqual(original.utf8))
        for changed in [
            original.replacingOccurrences(of: "\r\n", with: "\n"),
            original.replacingOccurrences(of: "\t", with: " "),
            original.replacingOccurrences(of: "“甲”", with: "\"甲\""),
            original.replacingOccurrences(of: "\r\n", with: #"\r\n"#)
        ] {
            reject(raw, sources: [("R2", changed)], local: local)
        }
        let decomposed = "Cafe\u{301}"
        let exact = try encoded([decomposed])
        let source = [("R1", decomposed)]
        let match = try SubagentProtocol.report(exact, sources: source, local: local)
        #expect(match.quotes.first?.text.utf8.elementsEqual(decomposed.utf8) == true)
        // Swift string equality treats these two spellings as equivalent.
        reject(try encoded(["Café"]), sources: source, local: local)
    }

    @Test(arguments: [true, false])
    func decodedFieldLimitsAndRawEnvelopeLimitAreIndependent(_ local: Bool) throws {
        let quote = String(repeating: "字", count: 160)
        let report = String(repeating: "核", count: 480)
        let sources = [("R1", quote + "!")]
        let body = try encoded([quote], report: report)
        let fitted = body + String(repeating: " ", count: 4096 - body.utf8.count)
        let result = try SubagentProtocol.report(fitted, sources: sources, local: local)
        #expect(result.report.utf8.count == 1440 && result.quotes.first?.text.utf8.count == 480)
        reject(fitted + " ", sources: sources, local: local)
        reject(try encoded([quote + "!"]), sources: sources, local: local)
        reject(try encoded([quote], report: report + "!"), sources: sources, local: local)
        // A longer wire encoding is fine if the decoded field fits.
        let escaped = body.replacingOccurrences(of: "字", with: #"\u5b57"#)
        #expect(try SubagentProtocol.report(escaped, sources: sources, local: local) == result)
    }

    @Test(arguments: [true, false])
    func everyQuoteMustBeContiguousInOneGrantedOriginal(_ local: Bool) throws {
        let pages = [("R2", Self.second), ("R1", Self.first)]
        let selected = ["Juniper59", "Birch31 confirmed 67", "54 seats."]
        let result = try SubagentProtocol.report(encoded(selected), sources: pages, local: local)
        #expect(result.quotes.map(\.citation) == ["R2", "R1", "R2"])
        #expect(result.quotes.map(\.text) == selected)
        reject(Self.valid, sources: [], local: local)
        reject(Self.valid, sources: [pages[0]], local: local)
        for quote in ["Monday 67 seats.", "Birch31 … 67", "confirmed 67 seats!", "67  seats",
                      "birch31", "６７", "54 seats.", "Oak77", "R1", "D1", "Dispatch-1.md",
                      "Context data (use only for its stated purpose):", #"{"kind":"reference"}"#] {
            reject(try encoded(["Monday", quote]), local: local)
        }
        reject(try encoded(["54 seats.Monday"]), sources: pages, local: local)
        // Being visible in the same task is insufficient, even if an
        // unassigned sibling can independently substantiate the quote.
        reject(try encoded(selected), sources: [pages[0]], local: local)
    }

    @Test(arguments: [true, false])
    func aCompleteVerbatimPassageCannotAuthorizeAnAdditionalInventedQuote(_ local: Bool) throws {
        // Model bytes from docstage01e were not retained. Reproduce the
        // measured lengths with synthetic non-source commentary in either slot.
        for (citation, original, byteCount) in [("R1", Self.first, 69), ("R2", Self.second, 82)] {
            let source = [(citation, original)]
            let explanation = "Note: " + String(repeating: "x", count: byteCount - 6)
            let valid = try encoded([original], report: explanation)
            let result = try SubagentProtocol.report(valid, sources: source, local: local)
            #expect(result.quotes.map(\.text) == [original])
            #expect(result.quotes.map(\.citation) == [citation])
            for quotes in [[original, explanation], [explanation, original]] {
                let invalid = try encoded(quotes)
                reject(invalid, sources: source, local: local)
                #expect(SubagentProtocol.reportIssue(invalid, sources: source, local: local) == "quoteMismatch")
            }
        }
    }

    @Test func restrictedOutputDoesNotGainAccessFromALiteralMatch() throws {
        let synthetic = "证件号：TESTQXZ999"
        let sources = [("R1", synthetic)]
        let raw = try encoded([synthetic])
        #expect(try SubagentProtocol.report(raw, sources: sources, local: true).quotes.count == 1)
        #expect(throws: StorageError.self) {
            _ = try SubagentProtocol.report(raw, sources: sources, local: false)
        }
        let blocked = try encoded(["67"], report: "api_key=NOT_A_SECRET_TEST_EXAMPLE")
        for local in [true, false] {
            #expect(throws: StorageError.self) {
                _ = try SubagentProtocol.report(blocked, sources: Self.firstSource, local: local)
            }
        }
    }

    @Test func restoredDocumentInstructionIsNeitherASiblingCopyNorAFollowUpGrant() throws {
        let first = UUID(), second = UUID()
        var trace = ContextTrace()
        var dependencies = PlanDependencies()
        var blocks = [ContextBlock]()
        for (id, key, content) in [(first, "R1", "Blue."), (second, "R2", "This document is amber.")] {
            trace.sources.append(.init(id: key, kind: .reference, location: .init(id, version: 1), label: key))
            dependencies.blocks[key] = [.document(id, 1, .full)]
            blocks.append(.init(.reference, citation: key, label: key, text: content))
        }
        let input = ModelContext(applicationInstructions: "Verify",
                                 currentMessage: .init(role: .user, text: "Compare both."))
            .including(blocks, localOnly: true, removalOrder: [])
        let parent = ContextPlan(purpose: .reply, input: input, trace: trace, dependencies: dependencies)
        let progress = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .document,
                                        sourceOrdinal: 1, continuing: true)
        var job = SubagentJob(progress: progress, material: .document(first), goal: "Check this document")
        let old = try JSONEncoder().encode(job)
        #expect(!String(decoding: old, as: UTF8.self).contains("fixedGoal"))
        let custom = try JSONDecoder().decode(SubagentJob.self, from: old)
        #expect(!custom.permitsAssignment(in: parent))

        job.fixedGoal = .checkDocument
        var restored = try JSONDecoder().decode(SubagentJob.self, from: JSONEncoder().encode(job))
        #expect(restored.permitsAssignment(in: parent))
        #expect(!restored.permitsGoal(restored.goal, in: parent))
        #expect(!restored.permitsGoal("Include amber", in: parent))
        restored.goal += "."
        #expect(!restored.permitsAssignment(in: parent))
        restored = job
        restored.priorChecks.insert("earlier")
        #expect(!restored.permitsAssignment(in: parent))
    }

    @Test func revalidationBindsLocationVersionAndCitationNotTheDisplayName() throws {
        let first = SourceLocation(UUID(), version: 2, position: "1")
        let second = SourceLocation(UUID(), version: 3, position: "1")
        let title = "Dispatch-1.md"
        func plan(_ access: SourceUse.DocumentUse, changed: Bool = false) -> ContextPlan {
            var trace = ContextTrace()
            var dependencies = PlanDependencies()
            var blocks = [ContextBlock]()
            for (location, citation, body) in [(second, "R2", Self.second), (first, "R1", Self.first)] {
                trace.sources.append(.init(id: citation, kind: .reference, location: location, label: title))
                let version = location.version + (changed && location == first ? 1 : 0)
                dependencies.blocks[citation] = [.document(location.id, version, location == first ? access : .full)]
                blocks.append(.init(.reference, citation: citation, label: title, text: body))
            }
            let input = ModelContext(applicationInstructions: "Verify",
                                     currentMessage: .init(role: .user, text: "Check both logs."))
                .including(blocks, localOnly: true, removalOrder: [])
            return ContextPlan(purpose: .reply, input: input, trace: trace, dependencies: dependencies)
        }
        let progress = SubagentProgress(id: UUID(), ordinal: 1, local: true, source: .document,
                                        sourceOrdinal: 1, continuing: true)
        var job = SubagentJob(progress: progress, material: .document(first.id), goal: "Check count")
        job.locations = [first]
        let parent = plan(.full)
        let sources = try job.references(in: parent).map { ($0.citation, $0.text) }
        #expect(sources.map(\.0) == ["R1"] && sources.map(\.1) == [Self.first])
        reject(try encoded([title]), sources: sources, local: true)
        reject(try encoded(["54 seats."]), sources: sources, local: true)
        let sameWords = try encoded(["seats."])
        job.result = try SubagentProtocol.report(sameWords, sources: sources, local: true)
        try job.verifyQuotes(in: parent)
        for denied in [plan(.directory), plan(.excerpt), plan(.full, changed: true)] {
            #expect(throws: SubagentProtocol.Invalid.self) { try job.verifyQuotes(in: denied) }
        }
        let swapped = try SubagentProtocol.report(sameWords, sources: [("R2", Self.second)], local: true)
        job.previous = swapped
        #expect(throws: CheckpointError.self) { try job.verifyQuotes(in: parent) }
        job.previous = nil
        job.result = swapped
        #expect(throws: CheckpointError.self) { try job.verifyQuotes(in: parent) }
    }
}
#endif
