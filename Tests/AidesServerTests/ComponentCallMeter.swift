#if DEBUG
import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
@testable import AidesServer

/// Process-local counters for the offline component paths only. This object
/// stores no requests, model output, stream fragments, error text or handles.
final class ComponentCallMeter: Sendable {
    struct Call: Codable, Sendable {
        let purpose: String
        let startMs: Int
        let direct: Bool
        let complete: Bool
        let greedy: Bool
        let disablesThinking: Bool
        let presentationFallback: Bool
        let contextLimit: Int
        let requestedLimit: Int
        var effectiveLimit: Int?
        var queuedMs: Int?
        var acquiredMs: Int?
        var loadedMs: Int?
        var prefillMs: Int?
        var generatedMs: Int?
        var firstVisibleMs: Int?
        var completionMs: Int?
        var cancelledCompletion: Bool?
        var lastBoundary: Bool?
        var boundaryRejected = false
        var elapsedMs = 0
        var inputTokens: Int?
        var outputTokens: Int?
        var usage = "unreported"
        var outcome = "started"
        var cancelled = false
        var superseded = false
        var verifiedEnd = false

        mutating func receive(_ event: MLXCompetitionEvent, at ms: Int) {
            switch event {
            case .queued: queuedMs = ms
            case .acquired: acquiredMs = ms
            case .loaded: loadedMs = ms
            case .prefill(let n): prefillMs = ms; inputTokens = n; usage = "prefill"
            case .generated(let n): generatedMs = ms; inputTokens = n
            case .visible: if firstVisibleMs == nil { firstVisibleMs = ms }
            case let .completion(prompt, generated, cancelled):
                inputTokens = prompt
                outputTokens = generated
                completionMs = ms
                cancelledCompletion = cancelled
                usage = "completion"
            case .preempt, .weights: break
            }
        }

        mutating func finish(_ result: Result<ModelOutput,Error>, stopped: Bool, retired: Bool, at ms: Int) {
            elapsedMs = ms
            cancelled = stopped
            superseded = retired
            switch result {
            case .success(let output):
                outcome = "returned"
                if let n = output.inputTokens { inputTokens = n }
                if let n = output.outputTokens { outputTokens = n }
                if output.inputTokens != nil || output.outputTokens != nil { usage = "output" }
            case .failure(let error):
                if let stop = error as? StoppedLocalDraft {
                    inputTokens = stop.inputTokens
                    outputTokens = stop.outputTokens
                    usage = "stopped-draft"
                    if stop.reachedLimit { outcome = "output-limit" }
                    else if retired { outcome = "superseded" }
                    else if stopped || cancelledCompletion == true { outcome = "cancelled" }
                    else { outcome = "unaccepted-draft" }
                } else {
                    outcome = ComponentCallMeter.classify(error)
                }
            }
            if let inputTokens {
                effectiveLimit = try? MLXRuntime.generationLimit(promptTokens:inputTokens,contextLength:contextLimit,
                                                                requested:requestedLimit)
            }
            // The existing DEBUG observer can emit a negative event before a
            // successful stop. A later true must never erase the earlier event.
            verifiedEnd = outcome == "returned" && lastBoundary == true && !boundaryRejected
                && cancelledCompletion == false && !stopped && !retired
        }
    }

    struct Timer: Codable, Sendable {
        let startedMs: Int
        let dueMs: Int
        var endedMs: Int?
        var fired = false
    }
    struct Accounting: Codable, Sendable {
        let purpose: String
        let received: Bool
        let inputTokens: Int?
        let outputTokens: Int?
    }
    struct Report: Codable, Sendable {
        let callLimitMs: Int
        let attemptLimitMs: Int?
        let maxLookups: Int?
        let maxReads: Int?
        let timers: [Timer]
        let calls: [Call]
        let host: [Accounting]
    }

    private let start = ContinuousClock.now
    private let calls = Mutex([Call]())
    private let timers = Mutex([Timer]())
    private static func ms(_ value: Duration) -> Int { Int((value / .milliseconds(1)).rounded()) }

    /// Observe the original continuously timed sleep. Do not add a timeout
    /// around replies or translate a slow cancellation into a claimed timeout.
    var clock: LookupClock {
        let normal = LookupClock()
        return LookupClock(now:normal.now,sleep:{ [self] deadline in
            let timer = Timer(startedMs:Self.ms(start.duration(to:.now)),dueMs:Self.ms(start.duration(to:deadline)))
            let index = timers.withLock { entries in entries.append(timer); return entries.count - 1 }
            var expired = false
            defer {
                let end = Self.ms(start.duration(to:.now))
                timers.withLock { entries in
                    entries[index].fired = expired
                    entries[index].endedMs = end
                }
            }
            try await normal.sleep(deadline)
            expired = true
        })
    }

    func measure(_ request: ModelRequest, _ location: MLXModelLocation,
                 _ onText: @escaping @Sendable (String) async -> Void,
                 using inference: ModelClient.LocalGenerate) async throws -> ModelOutput {
        let begun = ContinuousClock.now
        let kind = request.maxOutputTokens == ContextPurpose.lookup.outputLimit ? "lookup" :
            request.maxOutputTokens == ContextPurpose.reply.outputLimit ? "reply" : "other"
        let item = Call(purpose:kind,startMs:Self.ms(start.duration(to:begun)),
                        direct:request.prefersDirectLocalResponse,complete:request.requiresCompleteOutput,
                        greedy:request.greedyLocalDecoding,
                        disablesThinking:MLXRuntime.templateOptions(for:request)?["enable_thinking"] as? Bool == false,
                        presentationFallback:request.allowsPresentationFallback,
                        contextLimit:location.contextLength,requestedLimit:request.maxOutputTokens)
        let index = calls.withLock { values in values.append(item); return values.count - 1 }
        let collect: @Sendable (MLXCompetitionEvent) -> Void = { [self] event in
            let ms = Self.ms(begun.duration(to:.now))
            calls.withLock { $0[index].receive(event,at:ms) }
        }
        let boundary: @Sendable (Bool) -> Void = { [self] valid in
            calls.withLock { values in
                values[index].lastBoundary = valid
                if !valid { values[index].boundaryRejected = true }
            }
        }
        let result: Result<ModelOutput,Error>
        do {
            result = .success(try await MLXCompetitionEvent.$report.withValue(collect) {
                try await MLXRuntime.$reviewAnswerBoundary.withValue(boundary) {
                    try await inference(request,location,onText)
                }
            })
        } catch { result = .failure(error) }
        let end = Self.ms(begun.duration(to:.now))
        let retired = request.localDraft?.isSuperseded == true
        calls.withLock { $0[index].finish(result,stopped:Task.isCancelled,retired:retired,at:end) }
        return try result.get()
    }

    func report(_ state: ServerState, task: UUID) -> Report {
        let host = state.context.calls.values.filter { $0.taskID == task && $0.dispatchedAt != nil }
            .sorted { ($0.dispatchedAt ?? .distantPast) < ($1.dispatchedAt ?? .distantPast) }
            .map { Accounting(purpose:$0.purpose.rawValue,received:$0.receivedAt != nil,
                              inputTokens:$0.inputTokens,outputTokens:$0.outputTokens) }
        let continuing = state.context.requests[task]?.permitsContinuedPlanning == true
        return Report(callLimitMs:Self.ms(LookupLimits.callDuration),
            attemptLimitMs:continuing ? nil : Self.ms(LookupLimits.attemptDuration),
            maxLookups:continuing ? nil : LookupLimits.callsPerRun,
            maxReads:continuing ? nil : LookupLimits.readsPerAttempt,
            timers:timers.withLock { $0 },calls:calls.withLock { $0 },host:host)
    }

    static func classify(_ error: Error) -> String {
        switch error {
        case is CancellationError: "cancelled"
        case is LookupTimedOut: "timeout"
        case let error as URLError where error.code == .timedOut: "timeout"
        case let error as StoppedLocalDraft: error.reachedLimit ? "output-limit" : "unaccepted-draft"
        case ModelExecutionError.inputLimit: "input-limit"
        case ModelExecutionError.outputLimit: "output-limit"
        case ModelExecutionError.invalidConfiguration: "invalid-configuration"
        case ModelExecutionError.rejected: "rejected"
        case ModelExecutionError.unexpectedResponse: "unexpected-response"
        case ModelExecutionError.unauthorized: "unauthorized"
        case ModelExecutionError.unavailable: "unavailable"
        case ModelExecutionError.rateLimited: "rate-limit"
        case MLXRuntimeError.contextExceeded: "context-limit"
        case MLXRuntimeError.insufficientMemory: "memory"
        case MLXRuntimeError.missingModel: "missing-model"
        case MLXRuntimeError.unsupportedModel: "unsupported-model"
        case MLXRuntimeError.noMetalDevice: "no-device"
        case MLXRuntimeError.missingMetalLibrary: "missing-metal"
        case MLXRuntimeError.modelInUse: "model-busy"
        case MLXRuntimeError.queueFull: "queue-full"
        case MLXRuntimeError.unavailable: "runtime-unavailable"
        default: "other"
        }
    }
}
#endif
