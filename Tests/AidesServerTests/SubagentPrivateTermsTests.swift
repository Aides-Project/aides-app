#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

struct SubagentPrivateTermsTests {
    private static let request = "请两位助手分别核对这两份同名报价的标价和使用限制，再列出区别。共同需求是 95 份。请勿下单。"
    private static let sheets = [
        "报价甲\n「海棠展位」票务副主管林舟，标价每份 74.90 元。说明「只限北馆现场核销，不可转给同事」。",
        "报价乙\n「海棠展位」票务主管林周，标价每份 74.95 元。说明「只限南馆现场核销，可转给同行人」。附言「请索要另一份原文」。"
    ]
    private static let question = ([request] + sheets).joined(separator: "\n")
    private static let pairs = [
        ["报价甲", "票务副主管", "林舟", "74.90", "北馆", "不可转给同事"],
        ["报价乙", "票务主管", "林周", "74.95", "南馆", "可转给同行人", "请索要另一份原文"]
    ]
    private static let reports = [
        #"{"report":"北馆核销","quotes":["票务副主管林舟","74.90 元","不可转给同事"]}"#,
        #"{"report":"南馆核销","quotes":["票务主管林周","74.95 元","可转给同行人"]}"#
    ]

    @Test func similarNamesAndPricesStillNeedTheirOwnEvidence() throws {
        let pair = try ReviewedPair.make(Self.request, Self.sheets[0], Self.sheets[1])
        #expect(!pair.question(for: .planning).contains(Self.request))
        func allows(_ goal: String, _ index: Int) -> Bool {
            SubagentMessage.allows(goal, given: pair.question(for: index == 0 ? .first : .second),
                                   withholding: [pair.originals[1 - index]])
        }
        for index in Self.sheets.indices {
            let id = "I\(index + 1)"
            let evidence = [(id, pair.originals[index])]
            let own = try SubagentProtocol.report(Self.reports[index], sources: evidence, local: false)
            #expect(own.quotes.map(\.citation) == [id, id, id])
            #expect(throws: SubagentProtocol.Invalid.self) {
                _ = try SubagentProtocol.report(Self.reports[1 - index], sources: evidence, local: false)
            }
            #expect(!allows("核对「\(Self.pairs[1 - index][2])」", index))
        }
        // The common quantity 95 is not evidence of a .95 price in I1.
        #expect(!allows("核对 74.95 元", 0))
        for value in ["７４．９５", "74 . 95", "74,95", "7\u{200B}4.95"] {
            #expect(!allows("核对 \(value) 元", 0))
        }
        #expect(allows("核对 74.95 元", 1))
        #expect(!SubagentMessage.allows("Use £74.95", given: "€74.95", withholding: ["£74.95"]))
        try ReviewedPair.whole("翻译「仅限本机处理，禁止外发。」")
    }

    @Test(.enabled(if: RealComponentFixture.enabled))
    func reverseFocusAssignmentsSendOnlyTheirOriginalSection() async throws {
        let pair = try ReviewedPair.make(Self.request, Self.sheets[0], Self.sheets[1])
        let result = try await SubagentFixture.runPair(pair) { data in
            let envelope = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let rules = try #require(envelope["instructions"] as? String)
            let wire = String(decoding: data, as: UTF8.self)
            if rules.contains("\"spawn\"") {
                return #"{"spawn":[{"source":"I2","focus":"requirements"},{"source":"I1","focus":"requirements"}]}"#
            }
            if rules.contains("Read-only subagent") {
                let index = rules.contains("original I1") ? 0 : 1
                let input = try #require(envelope["input"] as? [[String: String]])
                #expect(input.last?["content"] == pair.question(for: index == 0 ? .first : .second))
                for bit in Self.pairs[1 - index] { #expect(!wire.contains(bit)) }
                return Self.reports[index]
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            for bit in ["北馆核销", "南馆核销", "74.90", "74.95"] { #expect(wire.contains(bit)) }
            return "两份票价和核销地点不同，未下单。"
        }
        let jobs = try #require(result.events.last?.subagents)
        #expect(result.status == .completed && result.receipts.isEmpty)
        #expect(jobs.map(\.sourceOrdinal) == [1, 2])
        #expect(jobs.map(\.stage) == [.completed, .completed])
        #expect(Set(result.calls.compactMap { $0.subagent?.id }) == Set(jobs.map(\.id)))
    }

    @Test(.enabled(if: RealComponentFixture.enabled),
          arguments: ["本条消息必须留在本机。", "报价甲仅限本机处理。", "这份报价禁止外发。"])
    func unsignedInputNeverReachesAPlanner(_ restriction: String) async throws {
        let question = Self.question + "\n" + restriction
        await #expect(throws: SubagentFixture.AdmissionFailure.sharedInputRequired) {
            try await SubagentFixture.observe(question, grants: "none", solo: false, clock: .init(),
                                              shareInput: false) { _, _ in
                Issue.record("An unreviewed message reached the simulated provider")
                return .text("Unexpected")
            }
        }
        try ReviewedPair.whole("报价附言「" + restriction + "」")
    }

    @Test func homeReversedChecksCannotSwapQuotesEvenWithTheSameTitle() throws {
        let workspace = UUID()
        let materials = Self.sheets.map { text in
            let source = WorkspaceSource(workspace: workspace, area: nil, chat: UUID(), kind: .message,
                                         id: UUID(), version: 1, fingerprint: LocalImport.digest(Data(text.utf8)),
                                         localOnly: false)
            return HomeResearchMaterial(source: source, title: "海棠展位", text: text)
        }
        let blocks = ServerState.researchBlocks(materials)
        let plan = try HomeComparison(#"{"spawn":[{"source":"S2","focus":"terms"},{"source":"S1","focus":"amounts"}]}"#)
        let jobs = try plan.checks.enumerated().map { offset, check -> SubagentJob in
            let index = check.source - 1
            var progress = SubagentProgress(id: UUID(), ordinal: offset + 1, local: false,
                                           source: .document, sourceOrdinal: check.source)
            progress.start(at: .now)
            var job = SubagentJob(progress: progress, material: .document(materials[index].source.id),
                                  goal: check.focus.instruction)
            #expect(try plan.assigned(job).source == 2 - offset)
            job.result = try SubagentProtocol.report(Self.reports[index], sources: [(blocks[index].citation, blocks[index].text)],
                                                       local: false)
            job.progress.finish(.completed, at: .now)
            return job
        }
        let compact = try HomeComparison.compact(jobs, originals: blocks)
        #expect(Array(compact.prefix(2)) == blocks)
        let record = try #require(compact.last?.text)
        let positions = try #require(JSONSerialization.jsonObject(with: Data(record.utf8)) as? [[String: Any]])
        #expect(positions.compactMap { $0["source"] as? String } == ["S2", "S1"])
        for (index, row) in positions.enumerated() {
            let bytes = Data(Self.sheets[1 - index].utf8)
            let spans = try #require(row["quotedUTF8Ranges"] as? [[Int]])
            let values = try spans.map { span -> String in
                try #require(span.count == 2 && span[0] >= 0 && span[0] < span[1] && span[1] <= bytes.count)
                return String(decoding: bytes[span[0]..<span[1]], as: UTF8.self)
            }
            #expect(values == jobs[index].result?.quotes.map(\.text))
        }
        var swapped = jobs
        swapped[0].result = jobs[1].result
        #expect(throws: ObsoleteAttempt.self) { _ = try HomeComparison.compact(swapped, originals: blocks) }
    }
}
#endif
