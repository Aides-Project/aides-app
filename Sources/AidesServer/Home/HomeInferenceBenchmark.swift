#if DEBUG
import AidesCore
import AidesExecution
import Darwin
import Synchronization
import Foundation

/// Runs only the Home classifier, in a fresh temporary store. No Host,
/// HTTP listener, user workspace, download, or notification is involved.
enum HomeInferenceBenchmark {
    @TaskLocal static var attempted: (@Sendable (Int) -> Void)?
    @TaskLocal static var dispatched: (@Sendable () -> Void)?

    struct Sample: Decodable {
        let id: String
        let evidence: [String]
        let window: Int?
        let foreground: String?
        let requiredEvidence: [Int]?
        let candidate: HomeDecision?

        var policy: String {
            if let candidate { return candidate.rawValue }
            return window != nil ? "fixed" : requiredEvidence == nil ? "default" : "adaptive"
        }

        var hasValidCoverage: Bool {
            if let candidate {
                return requiredEvidence == nil && window == nil && (candidate != .queuedCorrection || evidence.count == 2)
            }
            guard let indices = requiredEvidence else { return true }
            return window == nil && !indices.isEmpty && Set(indices).count == indices.count &&
                indices.allSatisfy { $0 > 0 && $0 <= evidence.count }
        }
    }

    private struct Observation: Encodable {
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
                  [nil, 512, 1_024, 2_048, 4_096, 8_192].contains(sample.window),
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

    static func run(environment: [String: String]) async throws {
        let input = try temporaryPath(environment["AIDES_HOME_INPUT"])
        let output = try temporaryPath(environment["AIDES_HOME_OUTPUT"])
        let cache = try temporaryPath(environment["AIDES_MODEL_CACHE_DIR"])
        let fm = FileManager.default
        let arm: HomeCompetition.Arm?
        if let mode = environment["AIDES_HOME_COMPETITION"] {
            guard let selected = HomeCompetition.Arm(rawValue: mode) else {
                throw StorageError("Choose soloCold, cold, soloHot or hot.")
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
            guard samples.count == 1, let sample = samples.first, sample.requiredEvidence == nil, sample.candidate == nil else {
                throw StorageError("Run one competition case per process.")
            }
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
            let started = ContinuousClock.now
            var result: HomeAssessment?
            var failure: String?
            let attempts = Mutex([Int]())
            let dispatches = Mutex(0)
            do {
                result = try await $attempted.withValue({ window in attempts.withLock { $0.append(window) } }) {
                    try await $dispatched.withValue({ dispatches.withLock { $0 += 1 } }) {
                        if let decision = sample.candidate {
                            let evidence = decision == .queuedCorrection
                                ? HomeQueuedCorrection(version: "", original: sample.evidence[0], queued: sample.evidence[1]).evidence
                                : sample.evidence
                            return try await inference.assess(model: model, evidence: evidence, decision: decision, validate: {})
                        }
                        if let required = sample.requiredEvidence {
                            return try await inference.assess(model: model, evidence: sample.evidence,
                                requiredEvidence: Set(required), allowExtendedWindow: true, validate: {})
                        }
                        return try await inference.benchmark(model: model, evidence: sample.evidence, window: sample.window)
                    }
                }
            } catch is CancellationError { throw CancellationError() }
              catch let error as HomeInferenceError { failure = String(describing: error) }
              catch let error as MLXRuntimeError { failure = String(describing: error) }
              catch let error as ModelExecutionError { failure = String(describing: error) }
              catch { failure = "withheld" }
            let duration = (ContinuousClock.now - started).components
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            let row = Observation(id: sample.id, model: id, revision: artifact.revision,
                policy: sample.policy, attemptedWindows: attempts.withLock { $0 },
                dispatches: dispatches.withLock { $0 }, requestedWindow: sample.window, window: result?.window, reason: result?.reason.rawValue,
                suggest: result?.suggest, references: result?.references, inputTokens: result?.inputTokens,
                outputTokens: result?.outputTokens,
                elapsedMS: Int(duration.seconds * 1_000 + duration.attoseconds / 1_000_000_000_000_000),
                peakRSSBytes: Int(usage.ru_maxrss), peakMLXBytes: MLXRuntime.reviewBenchmarkPeakBytes, error: failure)
            reports.append(try encoder.encode(row))
            reports.append(10)
        }
        try write(reports, to: output)
    }
}
#endif
