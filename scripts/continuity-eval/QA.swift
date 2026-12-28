// Injected only into an explicitly selected offline test package.
import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesExecution
@testable import AidesServer

// INCLUDE MLX FIXTURE
// INCLUDE FITTED INPUT

struct OfflineQAProbe {
    private struct Batch: Decodable {
        let variant: String?
        let system: String
        let questions: [String]
        let maxOutput: Int?
        let histories: [History]?
        let rawTurns: [[[String]]]?
        let thinking: String
        let greedy: Bool?
        let captureInput: Bool?
    }

    private struct History: Decodable {
        let turns: [[String]]
        let peer: Bool
        let documents: [SyntheticDocument]?
    }

    private struct SyntheticDocument: Decodable, Sendable {
        let name: String
        let text: String
    }

    private struct Observation: Encodable {
        let index: Int
        let greedy: Bool
        var result: String?
        var inputTokens: Int?
        var outputTokens: Int?
        var ms: Double?
        var ttft: Double?
        var peakBytes = 0
        var error: String?
        var stage: String?
        var seeded: Int?
        var fitted: Bool?
        var refits: Int?
        var inputBytes: Int?
        var maxOutput: Int?
        var atLimit: Bool?
        var rawTurnCount: Int?
        var truncated: Bool?
        var direct: Bool?
        var assemblyMS: Double?
        var verifiedDocuments: [Int]?
        var sentDocuments: [Int]?
        var fittedInput: FittedInput?
    }

    private actor FirstText {
        var fitted = false
        func fit() { fitted = true }
        var time: ContinuousClock.Instant?
        func note(_ instant: ContinuousClock.Instant) {
            if time == nil { time = instant }
        }
    }

    private func milliseconds(_ elapsed: Duration) -> Double {
        let parts = elapsed.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    private func ask(_ index: Int, batch: Batch, model: MLXModelLocation) async throws -> Observation {
        guard batch.histories == nil, let limit = batch.maxOutput else { throw ModelExecutionError.invalidConfiguration }
        let raw = batch.rawTurns != nil
        var messages = [ModelMessage]()
        if let rows = batch.rawTurns {
            guard rows.count == batch.questions.count, batch.system.isEmpty else {
                throw ModelExecutionError.invalidConfiguration
            }
            for pair in rows[index] {
                guard pair.count == 2 else { throw ModelExecutionError.invalidConfiguration }
                messages.append(.init(role: .user, text: pair[0], localOnly: true))
                messages.append(.init(role: .assistant, text: pair[1], localOnly: true))
            }
        }
        let context = ModelContext(applicationInstructions: batch.system, history: messages,
                                   currentMessage: .init(role: .user, text: batch.questions[index]))
        var request = ModelRequest(provider: .mlx, endpoint: model.directory, model: model.modelID,
                                   context: context, maxOutputTokens: limit, localModel: model,
                                   greedyLocalDecoding: batch.greedy ?? false,
                                   prefersDirectLocalResponse: batch.thinking == "off")
        // Keep real usage on a length stop without adopting partial text
        // or using requiresCompleteOutput, which changes template options.
        request.recordsLocalFailureUsage = raw
        let first = FirstText()
        var row = Observation(index: index, greedy: request.greedyLocalDecoding)
        if raw {
            row.rawTurnCount = messages.count / 2
            row.inputBytes = try context.inputBytes()
        }
        let start = ContinuousClock.now
        do {
            try await generate(request, model: model, first: first, start: start, row: &row) {
                if raw { await first.fit() }
            }
            if raw { row.truncated = false }
        } catch is CancellationError {
            throw CancellationError()
        } catch let usage as StoppedLocalDraft where raw {
            try Task.checkCancellation()
            row.ms = milliseconds(start.duration(to: .now))
            row.inputTokens = usage.inputTokens
            row.outputTokens = usage.outputTokens
            row.truncated = usage.reachedLimit
            row.error = usage.reachedLimit ? "outputLimit" : "incomplete"
            if let instant = await first.time { row.ttft = milliseconds(start.duration(to: instant)) }
        } catch {
            row.ms = milliseconds(start.duration(to: .now))
            row.error = error is MLXRuntimeError || error is ModelExecutionError
                ? String(describing: error) : "inferenceFailed"
            if raw, error as? ModelExecutionError == .outputLimit { row.truncated = true }
        }
        if raw {
            row.fitted = await first.fitted
            if let n = row.inputTokens, let m = row.outputTokens {
                row.atLimit = m >= min(model.contextLength - n, limit)
            }
        }
        row.peakBytes = MLXRuntime.reviewBenchmarkPeakBytes
        return row
    }

    private func generate(_ request: ModelRequest, model: MLXModelLocation, first: FirstText,
                          start: ContinuousClock.Instant, row: inout Observation,
                          beforeInference: @escaping @Sendable () async throws -> Void = {}) async throws {
        try request.validate()
        let output = try await MLXRuntime.shared.generate(request, local: model, beforeInference: beforeInference, onText: { chunk in
            let observed = ContinuousClock.now
            if chunk.contains(where: { !$0.isWhitespace }) { await first.note(observed) }
        })
        row.ms = milliseconds(start.duration(to: .now))
        row.inputTokens = output.inputTokens
        row.outputTokens = output.outputTokens
        // The runtime drops reasoning events. Do not export a response
        // containing literal reasoning delimiters from an unknown template.
        if output.text.range(of: #"(?i)</?(?:think|analysis|reasoning)>|<\|channel\|>analysis"#,
                             options: .regularExpression) != nil {
            row.error = "reasoningDelimiter"
        } else {
            row.result = output.text
            if let instant = await first.time { row.ttft = milliseconds(start.duration(to: instant)) }
        }
    }

    private func run(_ probe: String, evaluate: (Int, Batch, MLXExperiment, MLXModelLocation) async throws -> Observation) async throws {
        let root = URL(fileURLWithPath: __SYNTHETIC_DIRECTORY__).resolvingSymlinksInPath()
        if try MLXExperiment.relaunchIfNeeded(in: root, probe: probe, denyNetwork: true) { return }
        let options = try JSONDecoder().decode(MLXExperiment.Options.self, from: Data(contentsOf: root.appending(path: "mlx.json")))
        let batch = try JSONDecoder().decode(Batch.self, from: Data(contentsOf: root.appending(path: "input.json")))
        if let id = batch.variant, LocalModelCatalog.artifacts[id]?.revision != options.revision {
            throw StorageError("The requested variant does not match the installed model revision.")
        }
        let snapshot = try MLXExperiment(options: options, root: root)
        let variant = snapshot.artifact.variant
        let model = MLXModelLocation(modelID: variant.id,
            directory: snapshot.catalog.appending(path: variant.id, directoryHint: .isDirectory),
            supportsImages: variant.acceptsImages, weightBytes: variant.sizeBytes,
            contextLength: snapshot.window, keepLoaded: true)
        let start = ContinuousClock.now
        try await MLXRuntime.shared.warm(model)
        let warmMS = milliseconds(start.duration(to: .now))
        print("MLX QA \(variant.id) warmMS=\(warmMS) context=\(snapshot.window) maxOutput=\(batch.maxOutput.map { String($0) } ?? "product") thinking=\(batch.thinking)")
        try Data(variant.id.utf8).write(to: root.appending(path: "variant"), options: .withoutOverwriting)
        let results = root.appending(path: "observations.jsonl")
        try Data().write(to: results, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: results)
        defer { try? file.close() }
        for index in batch.questions.indices {
            try Task.checkCancellation()
            let row = try await evaluate(index, batch, snapshot, model)
            var encoded = try JSONEncoder().encode(row)
            encoded.append(0x0a)
            try file.write(contentsOf: encoded)
            print("QA \(index + 1)/\(batch.questions.count) \(row.error ?? "ok") ms=\(row.ms ?? 0)")
        }
        try await MLXRuntime.shared.unload(modelID: variant.id)
    }
}

// INDEPENDENT QA ENTRY
extension OfflineQAProbe {
    @Test func independentQuestions() async throws {
        try await run("OfflineQAProbe") { index, batch, _, model in
            try await ask(index, batch: batch, model: model)
        }
    }
}
