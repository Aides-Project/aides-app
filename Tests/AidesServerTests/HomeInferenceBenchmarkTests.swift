#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct HomeInferenceBenchmarkTests {
    @Test func isolatedInputCanCompareOneCaseAcrossSeveralWindows() throws {
        let text = """
        {"id":"pair-1","evidence":["A","B"],"window":512}
        {"id":"pair-1","evidence":["A","B"],"window":8192}
        {"id":"pair-2","evidence":["甲","乙"]}
        """
        let cases = try HomeInferenceBenchmark.cases(Data(text.utf8))
        #expect(cases.map(\.id) == ["pair-1", "pair-1", "pair-2"])
        #expect(cases.map(\.window) == [512, 8192, nil])
        for invalid in ["", "{}", String(text.prefix { $0 != "\n" }) + "\n" + text,
                        #"{"id":"case","evidence":["a","b"],"window":3000}"#] {
            #expect(throws: (any Error).self) { try HomeInferenceBenchmark.cases(Data(invalid.utf8)) }
        }
    }

    @Test func adaptiveCoverageNeverLeaksIntoTheFixedComparisonArm() throws {
        let cases = try HomeInferenceBenchmark.cases(Data("""
        {"id":"pair","evidence":["A","B"]}
        {"id":"pair","evidence":["A","B"],"requiredEvidence":[2,1]}
        {"id":"pair","evidence":["A","B"],"window":4096}
        """.utf8))
        #expect(cases.map(\.policy) == ["default","adaptive","fixed"])
        for invalid in ["[]", "[0]", "[3]", "[1,1]", "[1],\"window\":4096"] {
            let json = #"{"id":"x","evidence":["A","B"],"requiredEvidence":\#(invalid)}"#
            #expect(throws: StorageError.self) { try HomeInferenceBenchmark.cases(Data(json.utf8)) }
        }
    }

    @Test func pinnedCandidateAndManualWindowsAreDistinct() throws {
        let cases = try HomeInferenceBenchmark.cases(Data("""
        {"id":"q","candidate":"queuedCorrection","evidence":["A","B"]}
        {"id":"q","candidate":"handoff","evidence":["A","B","C"]}
        {"id":"q","candidate":"connection","evidence":["A","B"]}
        """.utf8))
        #expect(cases.map(\.policy) == ["queuedCorrection", "handoff", "connection"])
        #expect(cases.map { $0.candidate?.expectedReason } == [.conflict, .ready, .blocked])
        for suffix in [#","window":2048"#, #","requiredEvidence":[1,2]"#] {
            let invalid = #"{"id":"q","candidate":"queuedCorrection","evidence":["A","B"]\#(suffix)}"#
            #expect(throws: StorageError.self) { try HomeInferenceBenchmark.cases(Data(invalid.utf8)) }
        }
    }

    @Test func isolatedOutputNeverClobbersExistingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "observations.jsonl")
        #expect(throws: StorageError.self) { try HomeInferenceBenchmark.temporaryPath("/Applications/aides.jsonl") }
        #expect(throws: StorageError.self) { try HomeInferenceBenchmark.temporaryPath(nil) }
        try HomeInferenceBenchmark.write(Data("first".utf8), to: file)
        #expect(throws: (any Error).self) { try HomeInferenceBenchmark.write(Data("second".utf8), to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == "first")
    }

    @Test func fixedLongModesStayDistinctFromProductionRepliesAndRejectAmbiguousInputs() throws {
        let cases = try HomeInferenceBenchmark.cases(Data("""
        {"id":"pair","evidence":["A","B"],"window":16384}
        {"id":"pair","evidence":["A","B"],"window":32768}
        {"id":"pair","evidence":["A","B"],"window":65536}
        {"id":"pair","mode":"queuedCorrection","evidence":["A","B"],"window":32768}
        {"id":"pair","mode":"reply","question":"Why?","evidence":["A","B"],"window":32768}
        """.utf8))
        #expect(cases.map(\.policy) == ["fixed", "fixed", "fixed", "queuedCorrection", "reply"])
        #expect(cases.last?.includeReply != true)
        // The obsolete drafting flag has no effect on a regular reply.
        let legacy = try HomeInferenceBenchmark.cases(Data("""
        {"id":"legacy","evidence":[],"mode":"reply","question":"Revise","drafting":true,\
         "history":[{"question":"a","answer":"b"},{"question":"c","answer":"d"}]}
        """.utf8))
        #expect(legacy.first?.history?.map(\.answer) == ["b", "d"])
        for fields in [
            #""window":65535"#,
            #""window":8192,"includeReply":true"#,
            #""window":8192,"mode":"reply""#,
            #""window":16384,"mode":"queuedCorrection","question":"Why?""#,
            #""window":32768,"mode":"reply","question":"Why?","requiredEvidence":[1]"#,
            #""mode":"reply","question":" ""#,
            #""mode":"reply","question":"Revise","history":[{"question":"a","answer":"b"},{"question":"c","answer":""}]"#,
            #""mode":"queuedCorrection""#
        ] {
            let json = #"{"id":"pair","evidence":["A","B"],\#(fields)}"#
            #expect(throws: StorageError.self) { try HomeInferenceBenchmark.cases(Data(json.utf8)) }
        }
    }

    @Test func replyRecordingRequiresOnePrivateDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        let input = root.appending(path: "synthetic.jsonl")
        let output = root.appending(path: "report.jsonl")
        try Data().write(to: input)
        try HomeInferenceBenchmark.requirePrivateDirectory(input: input, output: output)
        #expect(throws: StorageError.self) {
            try HomeInferenceBenchmark.requirePrivateDirectory(input: input, output: root.deletingLastPathComponent())
        }
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: root.path)
        #expect(throws: StorageError.self) {
            try HomeInferenceBenchmark.requirePrivateDirectory(input: input, output: output)
        }
    }

    @Test func longArmsCarryWholeSyntheticRecordsAndDoNotRelaxProductionLimits() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try StateStore(directory: root.appending(path: "state"), defaultState: ServerState.newWorkspace())
        let cache = root.appending(path: "cache")
        let folder = cache.appending(path: "fixture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = Data(#"{"model_type":"fixture","quantization":{"bits":4}}"#.utf8)
        try config.write(to: folder.appending(path: "config.json"))
        try Data("test".utf8).write(to: folder.appending(path: ".aides-ready"))
        let artifact = LocalModelArtifact(id: "fixture", modelName: "Test", repository: "offline", revision: "test",
            architecture: "fixture", quantizationBits: 4, acceptsImages: false, contextLength: 65_536, memoryBytes: nil,
            files: [.init("config.json", Int64(config.count), "test")])
        let library = LocalModelLibrary(directory: cache, store: store, artifacts: ["fixture": artifact],
            reviewer: ReviewerResidency(runtime: ReviewTestRuntime()), transfer: { _, _, _, _ in throw CancellationError() })
        try await library.restoreProfiles()
        let model = try #require(await store.snapshot().app.models.first { $0.model == "fixture" })
        let requests = Mutex([ModelRequest]())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable }, localGenerate: { request, location, _ in
                requests.withLock { $0.append(request) }
                MLXCompetitionEvent.report?(.visible)
                return ModelOutput(text: request.homePurpose == .conversation ? "Synthetic result" : "No",
                                   inputTokens: location.contextLength == 4_096 ? 500 :
                                     location.contextLength == 16_384 ? 9_000 : 17_000, outputTokens: 4)
            })
        let inference = HomeInference(library: library, client: client, allowsBackground: { true })
        let first = String(repeating: "task notes ", count: 6_400) + "Last row"
        let records = [first, "Other task"]
        func run(_ fields: [String: Any], profile: ModelProfile) async throws -> HomeInferenceBenchmark.Observation {
            var row = fields
            row["id"] = "isolated"
            if row["evidence"] == nil { row["evidence"] = records }
            let data = try JSONSerialization.data(withJSONObject: row)
            let sample = try #require(try HomeInferenceBenchmark.cases(data).first)
            return try await HomeInferenceBenchmark.observe(sample, model: profile, revision: "test",
                                                             inference: inference, peakMLXBytes: { 0 })
        }
        let observation = try await run(["window": 16_384], profile: model)
        #expect(observation.window == 16_384 && observation.attemptedWindows == [16_384])
        #expect(observation.inputTokens == 9_000 && observation.dispatches == 1)
        let correction = try await run(["window": 32_768, "mode": "queuedCorrection"], profile: model)
        #expect(correction.window == 32_768 && correction.dispatches == 1)
        let turn = ["question": "Earlier?", "answer": "Pending."]
        var fields: [String: Any] = ["window": 32_768, "mode": "reply", "question": first,
                                    "language": "zh-Hans", "history": [turn]]
        let hidden = try await run(fields, profile: model)
        #expect(hidden.reply == nil && hidden.inputTokens == 17_000 && hidden.outputTokens == 4)
        #expect(hidden.firstTextMS != nil && hidden.dispatches == 1)
        let wire = String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self)
        #expect(!wire.contains("Last row") && !wire.contains("Synthetic result") && !wire.contains("Pending."))
        fields["includeReply"] = true
        let visible = try await run(fields, profile: model)
        #expect(visible.reply == "Synthetic result")
        let submitted = requests.withLock { $0 }
        try #require(submitted.count == 4)
        #expect(submitted[0].context.blocks.map(\.text) == records)
        #expect(submitted[1].context.blocks.first?.text.contains(first) == true)
        #expect(submitted[2].context.blocks.map(\.text) == records)
        #expect(submitted[2].context.currentMessage.text == first)
        #expect(submitted[2].context.history.map(\.text) == ["Earlier?", "Pending."])
        #expect(submitted[2].homePurpose == .conversation && submitted[2].context.localOnly)
        #expect(submitted[2].localModel?.contextLength == 32_768)

        let production = try await run(["mode": "reply", "question": "Review the blocked tasks.",
                                        "evidence": ["Task one", "Task two"]], profile: model)
        #expect(production.requestedWindow == nil && production.attemptedWindows == [65_536])
        #expect(production.dispatches == 1 && production.inputTokens == 17_000)
        let tooLarge = String(repeating: "x", count: ModelRequest.maximumInputBytes + 1)
        let excluded = try await run(["mode": "reply", "question": "Which one?", "evidence": [tooLarge]], profile: model)
        #expect(excluded.dispatches == 0 && excluded.error != nil)

        var small = model
        small.contextLength = 8_192
        let refused = try await run(["window": 16_384], profile: small)
        #expect(refused.error == "contextExceeded" && refused.dispatches == 0 && refused.attemptedWindows.isEmpty)
        let oversized = try await run(["window": 32_768, "evidence": [first, first + "a", first + "b", first + "c"]],
                                      profile: model)
        #expect(oversized.error == "inputLimit" && oversized.dispatches == 0)
        let tooLong = try await run(["window": 32_768, "evidence": [first + first, "other"]], profile: model)
        #expect(tooLong.error != nil && tooLong.dispatches == 0)
        fields["history"] = Array(repeating: turn, count: 7)
        let seven = try await run(fields, profile: model)
        #expect(seven.dispatches == 1 && seven.retainedTurns == 7 && seven.omittedTurns == 0)
        fields["history"] = Array(repeating: turn, count: ModelRequest.maximumMessages / 2)
        let beyondTransport = try await run(fields, profile: model)
        #expect(beyondTransport.dispatches == 0 && beyondTransport.error == "inputLimit")
        await #expect(throws: HomeInferenceError.insufficientEvidence) {
            try await inference.assess(model: model, evidence: records) {}
        }
        await #expect(throws: ModelExecutionError.inputLimit) {
            try await inference.reply(model: model, question: first, evidence: [], language: "en") {}
        }
        var large = model
        large.contextLength = 65_536
        let list = (1...6500).map { "Record \($0) – version \($0 * 7), link \($0 % 509)" }.joined(separator: "\n")
        try #require(list.utf8.count > 131_072)
        let extended = try await run(["window": 65_536, "mode": "reply", "question": "Which changed?",
                                      "evidence": [list, "A second record"]], profile: large)
        #expect(extended.window == 65_536 && extended.dispatches == 1)
        #expect(requests.withLock { $0.last?.context.blocks.first?.text } == list)
        let over = try await run(["window": 65_536, "evidence": [list + list, "A second record"]], profile: large)
        #expect(over.error == "inputLimit" && over.dispatches == 0)
        #expect(requests.withLock { $0.count } == submitted.count + production.dispatches + seven.dispatches + extended.dispatches)

        let mixed = [
            ["question": "The tripod label is DP-17.", "answer": "Noted."],
            ["question": "Review an unrelated manifest.", "answer": tooLarge],
            ["question": "Correction: tripod label DP-19.", "answer": "Updated."]
        ]
        var recall: [String: Any] = ["mode": "reply", "question": "Which label did I give the tripod?",
                                     "evidence": [String](), "history": mixed]
        let trimmed = try await run(recall, profile: model)
        // A production reply fits a contiguous suffix of whole pairs. A
        // matching word in the first pair cannot leap over the oversized one.
        #expect(trimmed.retainedIndices == [2] && trimmed.retainedTurns == 1 && trimmed.omittedTurns == 2)
        #expect(trimmed.historyFits?.last?.positions == [2])
        #expect(requests.withLock { $0.last?.context.history.map(\.text) } == ["Correction: tripod label DP-19.", "Updated."])
        #expect(trimmed.dispatches == 1 && trimmed.inputTokens == 17_000 && trimmed.reply == nil)
        let diagnostic = String(decoding: try JSONEncoder().encode(trimmed), as: UTF8.self)
        #expect(!diagnostic.contains("tripod") && !diagnostic.contains("DP-17") && !diagnostic.contains("Last row"))
        recall["history"] = [mixed[0], ["question": "Review an unrelated manifest.", "answer": first], mixed[2]]
        for length in [16_384, 32_768] {
            var configured = model
            configured.contextLength = length
            let full = try await run(recall, profile: configured)
            #expect(full.retainedIndices == [0, 1, 2] && full.omittedTurns == 0)
            #expect(full.attemptedWindows == [length] && full.dispatches == 1)
            #expect(full.inputTokens == (length == 16_384 ? 9_000 : 17_000))
            let request = try #require(requests.withLock { $0.last })
            #expect(request.generationBudget == .localWindow(length))
            #expect(request.context.history[3].text == first)
        }
        recall["window"] = 32_768
        let intact = try await run(recall, profile: model)
        #expect(intact.retainedIndices == [0, 1, 2] && intact.omittedTurns == 0)
        recall["window"] = nil
        recall["history"] = [mixed[1]]
        let missing = try await run(recall, profile: model)
        #expect(missing.dispatches == 1 && missing.error == nil && missing.omittedTurns == 1)
        #expect(missing.retainedIndices == [] && missing.historyFits?.last?.positions == [])
        #expect(requests.withLock { $0.last?.context.history.isEmpty } == true)
        recall["history"] = [mixed[0], ["question": "Correction: use QA-11 instead.", "answer": "Noted."]]
        recall["historyIndices"] = [0, 2]
        let gap = try await run(recall, profile: model)
        // A supplied index gap is trace metadata for this offline probe.
        // It cannot fabricate a missing pair or change admission by wording.
        #expect(gap.dispatches == 1 && gap.error == nil && gap.retainedIndices == [0, 1])
        #expect(gap.historyFits?.last?.positions == [0, 2])
        recall["history"] = [mixed[0], mixed[2]]
        let explicit = try await run(recall, profile: model)
        #expect(explicit.dispatches == gap.dispatches && explicit.retainedIndices == gap.retainedIndices)
        #expect(explicit.historyFits?.last?.positions == gap.historyFits?.last?.positions)
        for invalid in [[0], [1, 1], [2, 1], [-1, 0]] {
            recall["historyIndices"] = invalid
            await #expect(throws: StorageError.self) { try await run(recall, profile: model) }
        }
    }
}
#endif
