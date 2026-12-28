#if DEBUG
import AidesCore
import AidesExecution
import Darwin
import Synchronization
import Foundation

/// Runs Home inference in a fresh temporary store. No Host,
/// HTTP listener, user workspace, download, or notification is involved.
enum HomeInferenceBenchmark {
    @TaskLocal static var attempted: (@Sendable (Int) -> Void)?
    @TaskLocal static var dispatched: (@Sendable () -> Void)?

    @TaskLocal static var historyTrace: HistoryTrace?

    // Keep ephemeral model message identities strictly inside the process.
    // Positions refer to the supplied original history, even after a gap.
    struct HistoryFit: Encodable, Sendable {
        let window: Int
        let positions: [Int]
        let excerpts: [HomeHistoryExcerpt.Rows]?
    }

    final class HistoryTrace: Sendable {
        private struct State {
            var source = [UUID: Int]()
            var required: [Int]?
            var fits = [HistoryFit]()
            var attribution = [HomeReplyHistory.Attribution]()
        }
        private let state = Mutex(State())
        // Only the CPU admission test supplies a byte ceiling. Neither
        // the CLI nor a model request can set it through the input file.
        private let preflightBytes: Int?
        init(preflightBytes: Int? = nil) { self.preflightBytes = preflightBytes }
        func bind(ids: [UUID], positions: [Int], required: Set<Int>) {
            guard ids.count == positions.count else { return }
            state.withLock { trace in
                trace.source = Dictionary(uniqueKeysWithValues: zip(ids, positions))
                trace.required = required.sorted().map { positions[$0] }
            }
        }
        func attempt(window: Int, context: ModelContext, excerpts: [HomeHistoryExcerpt.Rows]?) throws {
            state.withLock { trace in
                let positions = context.history.compactMap { $0.sourceMessageID }.compactMap { trace.source[$0] }
                trace.fits.append(HistoryFit(window: window, positions: positions, excerpts: excerpts))
            }
            if let preflightBytes, try context.inputBytes() > preflightBytes { throw MLXRuntimeError.contextExceeded }
        }
        func record(_ event: HomeReplyHistory.Attribution) {
            state.withLock { trace in
                if !trace.attribution.contains(event) { trace.attribution.append(event) }
            }
        }
        var attribution: [HomeReplyHistory.Attribution] { state.withLock { $0.attribution } }
        var required: [Int]? { state.withLock { $0.required } }
        var fits: [HistoryFit] { state.withLock { $0.fits } }
    }

    static func tracingHistory<Value>(_ trace: HistoryTrace?, operation: () async throws -> Value) async rethrows -> Value {
        try await $historyTrace.withValue(trace) {
            try await HomeReplyHistory.$attribution.withValue({ event in trace?.record(event) }, operation: operation)
        }
    }

    static let windows = [512, 1_024, 2_048, 4_096, 8_192, 16_384, 32_768, 65_536]
    static func fieldBytes(for window: Int) -> Int { window == 65_536 ? 393_216 : 131_072 }
    static func contextBytes(for window: Int) -> Int { window == 65_536 ? 655_360 : 262_144 }

    struct Sample: Decodable, Sendable {
        enum Mode: String, Decodable, Sendable { case queuedCorrection, reply }
        struct Turn: Decodable, Sendable {
            let question: String
            let answer: String
        }

        let id: String
        let evidence: [String]
        let window: Int?
        let foreground: String?
        let requiredEvidence: [Int]?
        let candidate: HomeDecision?
        let mode: Mode?
        let question: String?
        let language: String?
        let history: [Turn]?
        let historyIndices: [Int]?
        let includeReply: Bool?
        let drafting: Bool?

        var policy: String {
            if let mode { return mode.rawValue }
            if let candidate { return candidate.rawValue }
            return window != nil ? "fixed" : requiredEvidence == nil ? "default" : "adaptive"
        }

        var hasValidCoverage: Bool {
            if mode == .reply {
                if let indices = historyIndices {
                    guard window == nil, drafting != true, indices.count == history?.count,
                          indices.allSatisfy({ $0 >= 0 }), indices == Set(indices).sorted() else { return false }
                }
                guard candidate == nil, requiredEvidence == nil,
                      let question, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      (language?.utf8.count ?? 0) <= 32, (history?.count ?? 0) <= (drafting == true ? 1 : 6),
                      evidence.count <= HomeInferencePurpose.conversation.evidenceLimit else { return false }
                return (history ?? []).allSatisfy { !$0.question.isEmpty && !$0.answer.isEmpty }
            }
            guard question == nil, history == nil, historyIndices == nil, language == nil, includeReply == nil,
                  drafting == nil else { return false }
            if mode == .queuedCorrection {
                return window != nil && foreground == nil && candidate == nil && requiredEvidence == nil && evidence.count == 2
            }
            if let candidate {
                return requiredEvidence == nil && window == nil && (candidate != .queuedCorrection || evidence.count == 2)
            }
            guard let indices = requiredEvidence else { return true }
            return window == nil && !indices.isEmpty && Set(indices).count == indices.count &&
                indices.allSatisfy { $0 > 0 && $0 <= evidence.count }
        }

        /// Bound raw fields before materializing the escaped model context.
        /// HomeInference separately limits the complete formatted prompt.
        func validateFixedInput() throws {
            guard let window else { return }
            let limit = mode == .reply ? HomeInferencePurpose.conversation : .observation
            guard evidence.count <= limit.evidenceLimit else { throw HomeInferenceError.insufficientEvidence }
            let fields = evidence + [question ?? ""] + (history ?? []).flatMap { [$0.question, $0.answer] }
            guard fields.allSatisfy({ $0.utf8.count <= HomeInferenceBenchmark.fieldBytes(for: window) }),
                  fields.reduce(0, { $0 + $1.utf8.count }) <= HomeInferenceBenchmark.contextBytes(for: window) else {
                throw ModelExecutionError.inputLimit
            }
        }
    }

    struct Observation: Encodable, Sendable {
        let id: String
        let model: String
        let revision: String
        let policy: String
        let attemptedWindows: [Int]
        let dispatches: Int
        let requestedWindow: Int?
        let window: Int?
        let reason: String?
        let suggest: Bool?
        let references: [String]?
        let inputTokens: Int?
        let outputTokens: Int?
        let firstTextMS: Double?
        let reply: String?
        let retainedTurns: Int?
        let omittedTurns: Int?
        let retainedIndices: [Int]?
        let requiredPositions: [Int]?
        let historyFits: [HistoryFit]?
        let historyAttribution: [HomeReplyHistory.Attribution]?
        let elapsedMS: Int
        let peakRSSBytes: Int
        let peakMLXBytes: Int
        let error: String?
    }

    static func cases(_ data: Data) throws -> [Sample] {
        var seen = Set<String>()
        let lines: [Data] = data.split(separator: 10)
        guard (1...2_000).contains(lines.count) else { throw StorageError("Provide 1 to 2,000 synthetic cases.") }
        return try lines.map { line in
            let sample = try JSONDecoder().decode(Sample.self, from: line)
            guard (1...128).contains(sample.id.utf8.count), sample.hasValidCoverage,
                  sample.window.map({ windows.contains($0) }) ?? true,
                  seen.insert("\(sample.id):\(sample.policy):\(sample.window ?? 0)").inserted else {
                throw StorageError("Check case identifiers, comparison windows, and duplicate cases.")
            }
            return sample
        }
    }

    static func temporaryPath(_ path: String?) throws -> URL {
        guard let path, path.hasPrefix("/") else { throw StorageError("Provide absolute temporary paths.") }
        // Resolve the parent independently for a not-yet-created output.
        let requested = URL(fileURLWithPath: path)
        let parent = requested.deletingLastPathComponent().resolvingSymlinksInPath()
        let url = parent.appending(path: requested.lastPathComponent).resolvingSymlinksInPath().standardizedFileURL
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix("/private/tmp/") || url.path.hasPrefix(temporary.path + "/") else {
            throw StorageError("Use only an isolated temporary directory.")
        }
        return url
    }

    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .withoutOverwriting)
    }

    static func requirePrivateDirectory(input: URL, output: URL) throws {
        let directory = input.deletingLastPathComponent()
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard directory.path == output.deletingLastPathComponent().path,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else {
            throw StorageError("Save synthetic replies only within one private temporary directory.")
        }
    }

    static func run(environment: [String: String]) async throws {
        let input = try temporaryPath(environment["AIDES_HOME_INPUT"])
        let output = try temporaryPath(environment["AIDES_HOME_OUTPUT"])
        let cache = try temporaryPath(environment["AIDES_MODEL_CACHE_DIR"])
        let fm = FileManager.default
        let arm: HomeCompetition.Arm?
        if let mode = environment["AIDES_HOME_COMPETITION"] {
            guard let selected = HomeCompetition.Arm(rawValue: mode) else {
                throw StorageError("Choose soloCold, cold, soloHot, hot or prefill.")
            }
            arm = selected
        } else { arm = nil }
        guard let id = environment["AIDES_HOME_MODEL"], let artifact = LocalModelCatalog.artifacts[id] else {
            throw HomeInferenceError.unavailable
        }
        let foregroundID = arm == nil ? id : (environment["AIDES_HOME_FOREGROUND_MODEL"] ?? id)
        let selected = Set([id, foregroundID])
        let artifacts = LocalModelCatalog.artifacts.filter { selected.contains($0.key) }
        let properties = try input.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard properties.isRegularFile == true, let bytes = properties.fileSize, bytes <= 8_388_608,
              !fm.fileExists(atPath: output.path), !output.path.hasPrefix(cache.path + "/"),
              artifacts.count == selected.count,
              try Set(fm.contentsOfDirectory(atPath: cache.path)) == selected,
              artifacts.allSatisfy({ LocalModelDownload.isComplete($0.value, in: cache.appending(path: $0.key)) }) else {
            throw StorageError("Use synthetic JSONL, a new output path and an isolated cache with only the selected models.")
        }
        let samples = try cases(Data(contentsOf: input))
        if samples.contains(where: { $0.includeReply == true }) {
            try requirePrivateDirectory(input: input, output: output)
        }
        let directory = fm.temporaryDirectory.appending(path: "aides-home-evaluation-" + UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: directory) }
        let store = try StateStore(directory: directory, defaultState: ServerState.newWorkspace())
        let library = LocalModelLibrary(directory: cache, store: store, artifacts: artifacts,
                                        transfer: { _, _, _, _ in throw CancellationError() })
        try await library.restoreProfiles()
        let app = await store.snapshot().app
        func profile(_ variant: String) throws -> ModelProfile {
            let id = app.models.first { $0.model == variant }?.id
            guard let selected = HomeInference.profile(id, in: app) else { throw HomeInferenceError.unavailable }
            return selected
        }
        let model = try profile(id)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let arm {
            guard samples.count == 1, let sample = samples.first, sample.requiredEvidence == nil,
                  sample.candidate == nil, sample.mode != .queuedCorrection, sample.includeReply != true,
                  sample.historyIndices == nil else {
                throw StorageError("Run one competition case per process.")
            }
            try sample.validateFixedInput()
            let result = try await HomeCompetition.run(arm: arm, sample: sample, library: library,
                                                       model: model, foregroundModel: profile(foregroundID))
            var data = try encoder.encode(result)
            data.append(10)
            try write(data, to: output)
            return
        }
        let inference = HomeInference(library: library)
        var reports = Data()
        for sample in samples {
            try Task.checkCancellation()
            let row = try await observe(sample, model: model, revision: artifact.revision, inference: inference)
            reports.append(try encoder.encode(row))
            reports.append(10)
        }
        try write(reports, to: output)
    }

    private struct Result: Sendable {
        var assessment: HomeAssessment?
        var answer: HomeInference.Answer?
    }

    private static func evaluate(_ sample: Sample, model: ModelProfile, inference: HomeInference) async throws -> Result {
        try sample.validateFixedInput()
        let local = try sample.window.map { try inference.benchmark(at: $0) } ?? inference
        if let question = sample.question, sample.mode == .reply {
            let answer = try await local.reply(model: model, question: question, evidence: sample.evidence,
                history: (sample.history ?? []).map { ($0.question, $0.answer) }, historyIndices: sample.historyIndices,
                language: sample.language ?? "en", drafting: sample.drafting == true) {}
            return Result(answer: answer)
        }
        let assessment: HomeAssessment
        if let decision = sample.mode == .queuedCorrection ? HomeDecision.queuedCorrection : sample.candidate {
            assessment = try await local.assess(model: model, evidence: sample.evidence, decision: decision, validate: {})
        } else if let required = sample.requiredEvidence {
            assessment = try await local.assess(model: model, evidence: sample.evidence,
                requiredEvidence: Set(required), allowExtendedWindow: true, validate: {})
        } else {
            assessment = try await local.assess(model: model, evidence: sample.evidence) {}
        }
        return Result(assessment: assessment)
    }

    static func observe(_ sample: Sample, model: ModelProfile, revision: String, inference: HomeInference,
                        peakMLXBytes: @Sendable () -> Int = { MLXRuntime.reviewBenchmarkPeakBytes }) async throws -> Observation {
        let meter = HomeCompetition.Meter()
        let history = sample.mode == .reply ? HistoryTrace() : nil
        let attempts = Mutex([Int]())
        let dispatches = Mutex(0)
        var result: Result?
        var failure: String?
        do {
            result = try await MLXCompetitionEvent.$report.withValue({ event in _ = meter.record(event) }) {
                try await $attempted.withValue({ window in attempts.withLock { $0.append(window) } }) {
                    try await $dispatched.withValue({ dispatches.withLock { $0 += 1 } }) {
                        try await tracingHistory(history) {
                            try await evaluate(sample, model: model, inference: inference)
                        }
                    }
                }
            }
        } catch is CancellationError { throw CancellationError() }
          catch let error as HomeInferenceError { failure = String(describing: error) }
          catch let error as MLXRuntimeError { failure = String(describing: error) }
          catch let error as ModelExecutionError { failure = String(describing: error) }
          catch { failure = "withheld" }
        let timing = meter.finish()
        let attemptedWindows = attempts.withLock { $0 }
        let assessment = result?.assessment
        let answer = result?.answer?.output
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Observation(id: sample.id, model: model.model, revision: revision,
            policy: sample.policy, attemptedWindows: attemptedWindows,
            dispatches: dispatches.withLock { $0 }, requestedWindow: sample.window,
            window: assessment?.window ?? timing.window ?? attemptedWindows.last, reason: assessment?.reason.rawValue,
            suggest: assessment?.suggest, references: assessment?.references,
            inputTokens: assessment?.inputTokens ?? answer?.inputTokens ?? timing.inputTokens,
            outputTokens: assessment?.outputTokens ?? answer?.outputTokens ?? timing.outputTokens,
            firstTextMS: timing.firstTextMS, reply: sample.includeReply == true ? answer?.text : nil,
            retainedTurns: result?.answer?.retained, omittedTurns: result?.answer?.omitted,
            retainedIndices: result?.answer?.retainedIndices,
            requiredPositions: history?.required, historyFits: history?.fits, historyAttribution: history?.attribution,
            elapsedMS: Int(timing.elapsedMS), peakRSSBytes: Int(usage.ru_maxrss), peakMLXBytes: peakMLXBytes(), error: failure)
    }
}
#endif
