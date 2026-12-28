#if DEBUG
import AidesCore
import AidesExecution
import Darwin
import Foundation
import Synchronization

/// One sample per launch keeps cold and warm process peaks comparable.
/// The foreground request is an ordinary local streaming generation, not a
/// Home conversation. The only thing allowed to preempt is the MLX arbiter.
enum HomeCompetition {
    enum Arm: String, Codable, Sendable {
        case soloCold, cold, soloHot, hot, prefill
        var warm: Bool { self == .soloHot || self == .hot || self == .prefill }
        var competing: Bool { self == .cold || self == .hot || self == .prefill }
    }

    struct Timing: Encodable, Sendable {
        var elapsedMS = 0.0
        var window: Int?
        var queuedMS: Double?
        var acquiredMS: Double?
        var queueWaitMS: Double?
        var preemptRequestedMS: Double?
        var firstReadMS: Double?
        var reportedWeightBytes: Int64?
        var totalWeightBytes: Int64?
        var loadedMS: Double?
        var prefillMS: Double?
        var generationMS: Double?
        var firstTextMS: Double?
        var inputTokens: Int?
        var outputTokens: Int?
        var stopped: Bool?
        var error: String?
    }

    final class Meter: Sendable {
        private let started = ContinuousClock.now
        private let state = Mutex(Timing())

        var elapsed: Double {
            let time = (ContinuousClock.now - started).components
            return Double(time.seconds) * 1_000 + Double(time.attoseconds) / 1e15
        }

        @discardableResult
        func record(_ event: MLXCompetitionEvent, for arm: Arm? = nil) -> Bool {
            let now = elapsed
            return state.withLock { value in
                switch event {
                case .queued(let window):
                    value.window = window
                    value.queuedMS = now
                case .acquired:
                    value.acquiredMS = now
                    value.queueWaitMS = value.queuedMS.map { now - $0 }
                case .preempt: value.preemptRequestedMS = now
                case .weights(let read, let total):
                    value.reportedWeightBytes = read
                    value.totalWeightBytes = total
                    if read > 0, read < total, value.firstReadMS == nil {
                        value.firstReadMS = now
                        return arm == .cold
                    }
                case .loaded: value.loadedMS = now
                case .prefill(let input):
                    value.prefillMS = now
                    value.inputTokens = input
                    return arm == .prefill
                case .generated(let input):
                    value.generationMS = now
                    value.inputTokens = input
                    return arm == .hot
                case .visible: value.firstTextMS = now
                case .completion(let input, let output, let cancelled):
                    value.inputTokens = input
                    value.outputTokens = output
                    value.stopped = cancelled
                }
                return false
            }
        }

        func finish(error: String? = nil) -> Timing {
            var value = state.withLock { $0 }
            value.elapsedMS = elapsed
            value.error = error
            if value.firstReadMS != nil, value.inputTokens == nil,
               error == "cancelled" || error == "modelInUse" {
                value.inputTokens = 0
                value.outputTokens = 0
            }
            return value
        }
    }

    struct Report: Encodable {
        let id: String
        let arm: Arm
        let model: String
        let foregroundModel: String
        let revision: String?
        let foregroundRevision: String?
        let requestedWindow: Int?
        let foregroundStartMS: Double
        let foreground: Timing
        let background: Timing?
        let preempted: Bool
        let peakRSSBytes: Int
        let peakMLXBytes: Int
    }

    static func interrupted(_ arm: Arm, _ front: Timing, _ back: Timing?) -> Bool {
        guard front.preemptRequestedMS != nil, let back,
              back.error == "cancelled" || back.error == "modelInUse" else { return false }
        switch arm {
        case .soloCold, .soloHot: return false
        case .cold:
            guard let read = back.reportedWeightBytes, let total = back.totalWeightBytes else { return false }
            return back.loadedMS == nil && read > 0 && read < total
        case .hot: return back.stopped == true
        case .prefill: return back.prefillMS != nil && back.generationMS == nil
        }
    }

    private static func measure(_ meter: Meter, arm: Arm? = nil, wake: AsyncStream<Void>.Continuation? = nil,
                                operation: @escaping @Sendable () async throws -> Void) async -> Timing {
        defer { wake?.finish() }
        do {
            try await MLXCompetitionEvent.$report.withValue({ event in
                if meter.record(event, for: arm) { wake?.yield(()) }
            }) {
                try await operation()
            }
            return meter.finish()
        } catch is CancellationError { return meter.finish(error: "cancelled") }
          catch let error as HomeInferenceError { return meter.finish(error: String(describing: error)) }
          catch let error as MLXRuntimeError { return meter.finish(error: String(describing: error)) }
          catch let error as ModelExecutionError { return meter.finish(error: String(describing: error)) }
          catch { return meter.finish(error: "withheld") }
    }

    private static func foreground(_ question: String, model: ModelProfile, library: LocalModelLibrary) async throws {
        var bounded = model
        bounded.contextLength = min(8_192, model.contextLength ?? 8_192)
        let input = ModelContext(applicationInstructions: "Answer the question briefly.",
                                 currentMessage: .init(role: .user, text: question, localOnly: true))
        try CloudBoundary.validate(input, local: true)
        try await library.withModel(bounded) { location in
            let request = ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                context: input, maxOutputTokens: 128, localModel: location,
                greedyLocalDecoding: true, prefersDirectLocalResponse: true)
            _ = try await ModelClient().generateStreaming(request) { _ in }
        }
    }

    static func run(arm: Arm, sample: HomeInferenceBenchmark.Sample, library: LocalModelLibrary,
                    model: ModelProfile, foregroundModel: ModelProfile) async throws -> Report {
        let question = sample.foreground ?? "What is 17 plus 25? Give only the number."
        guard !question.isEmpty, question.utf8.count <= 8_192 else { throw ModelExecutionError.inputLimit }
        if arm.warm {
            let profiles = model.id == foregroundModel.id ? [model] : [model, foregroundModel]
            for profile in profiles {
                try await foreground("Reply OK.", model: profile, library: library)
            }
        }
        let runtime = MLXRuntime.shared
        guard await runtime.hasLoaded(modelID: model.model) == arm.warm,
              await runtime.hasLoaded(modelID: foregroundModel.model) == arm.warm else {
            throw StorageError("The requested initial model residency could not be established.")
        }

        let front: Timing
        let back: Timing?
        let start: Double
        let ask: @Sendable () async throws -> Void = {
            try await foreground(question, model: foregroundModel, library: library)
        }
        if arm.competing {
            let meter = Meter()
            let (events, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            async let background = measure(meter, arm: arm, wake: wake) {
                let inference = HomeInference(library: library)
                if sample.mode == .reply, let prompt = sample.question {
                    let local = try sample.window.map { try inference.benchmark(at: $0) } ?? inference
                    _ = try await local.reply(model: model, question: prompt, evidence: sample.evidence,
                        history: (sample.history ?? []).map { ($0.question, $0.answer) },
                        language: sample.language ?? "en", drafting: sample.drafting == true) {}
                } else {
                    _ = try await inference.benchmark(model: model, evidence: sample.evidence, window: sample.window)
                }
            }
            // A failed or completed background call also finishes this stream.
            // Record that case, but never score it as an actual preemption.
            for await _ in events { break }
            try Task.checkCancellation()
            start = meter.elapsed
            front = await measure(Meter(), operation: ask)
            back = await background
        } else {
            start = 0
            front = await measure(Meter(), operation: ask)
            back = nil
        }
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Report(id: sample.id, arm: arm, model: model.model, foregroundModel: foregroundModel.model,
            revision: LocalModelCatalog.artifacts[model.model]?.revision,
            foregroundRevision: LocalModelCatalog.artifacts[foregroundModel.model]?.revision,
            requestedWindow: sample.window, foregroundStartMS: start, foreground: front, background: back,
            preempted: interrupted(arm, front, back), peakRSSBytes: Int(usage.ru_maxrss),
            peakMLXBytes: MLXRuntime.reviewBenchmarkPeakBytes)
    }
}
#endif
