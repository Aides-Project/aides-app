import AidesCore
import enum AidesExecution.MLXRuntimeError
import enum AidesExecution.ModelExecutionError
import Foundation

/// A single background slot belongs to the host, independent of window count.
/// Waiting uses a committed-write stream and one timer for the next deadline.
actor HomeCoordinator {
    private var running = false
    private var assessment: (token: UUID, work: HomeObservation, task: Task<Void, Never>)?
    private var timer: Task<Void, Never>?
    private var deadline: Date?
    private var retries = HomeBackoff()

    func interrupt() {
        assessment?.task.cancel()
    }

    func start(_ service: AidesService) async {
        guard !running else { return }
        running = true
        defer { running = false }
        await service.store.observingWrites { writes in
            await self.observe(service, writes: writes)
        }
    }

    private func observe(_ service: AidesService, writes: AsyncStream<Void>) async {
        let (events, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            for await _ in writes { wake.yield(()) }
        }
        wake.yield(())
        for await _ in events {
            if Task.isCancelled { break }
            var state = await service.store.snapshot()
            let now = Date.now
            if let due = state.homeAgent?.nextCheck, due <= now {
                do {
                    try await service.homeTick(now: now)
                    state = await service.store.snapshot()
                } catch {
                    schedule(now.addingTimeInterval(3), wake: wake)
                    continue
                }
            }
            let selected = state.homeAgent?.settings.modelID
            retries.retain(Set(state.homeAgent?.entries.keys.map { $0 } ?? []), model: selected)
            let retry = state.homeAgent?.active(now) == true && state.homeAgent?.settings.suggestions == true
                ? retries.next(after: now) : nil
            schedule([state.homeAgent?.nextCheck, retry].compactMap { $0 }.min(), wake: wake)
            if let assessment {
                if !assessment.work.valid(in: state, now: .now) { assessment.task.cancel() }
                continue
            }
            guard let ledger = state.homeAgent, let model = HomeInference.profile(ledger.settings.modelID, in: state.app),
                  ledger.settings.suggestions, ledger.active(now), !ledger.entries.isEmpty else { continue }
            let attempted = retries.blocked(model: model.id, now: now)
            guard let work = HomeObservation.next(in: state, model: model, now: now, excluding: attempted) else { continue }
            let token = UUID()
            assessment = (token, work, Task(priority: .background) {
                // Coalesce bursts without deferring a known expiry or a foreground task.
                do {
                    try await Task.sleep(for: .milliseconds(350))
                    try await work.perform(in: service.store) {
                        try await service.homeInference.assess(
                            model: model, evidence: work.evidence, decision: work.decision
                        ) {
                            guard await work.valid(in: service.store.snapshot(), now: .now) else { throw CancellationError() }
                        }
                    }
                } catch is CancellationError {
                    // Back off even if a different MLX user preempted the GPU
                    // without a durable task transition.
                    retries.deferAttempt(work.item.version, model: model.id, now: .now, interrupted: true)
                } catch {
                    // No tight retry loop on a cold model, power restriction or timeout.
                    retries.deferAttempt(work.item.version, model: model.id, now: .now, interrupted: false)
                }
                if assessment?.token == token { assessment = nil }
                wake.yield(())
            })
        }
        wake.finish()
        observer.cancel()
        timer?.cancel()
        timer = nil
        deadline = nil
        interrupt()
        await assessment?.task.value
        await observer.value
    }

    private func schedule(_ date: Date?, wake: AsyncStream<Void>.Continuation) {
        guard deadline != date else { return }
        timer?.cancel()
        deadline = date
        guard let date else { return }
        timer = Task {
            // ContinuousClock includes sleep. Recheck civil time when woken.
            do {
                while date > .now {
                    try await Task.sleep(for: .seconds(min(3600, max(0, date.timeIntervalSinceNow))))
                }
                try Task.checkCancellation()
                deadline = nil
                wake.yield(())
            } catch {}
        }
    }
}

struct HomeObservation: Sendable {
    /// Stored on the versioned ledger entry. Changes above the last allowed
    /// window cannot make a previously oversized prompt fit.
    struct Capacity: Codable, Equatable, Sendable {
        let profile: UUID
        let variant: String
        let revision: String?
        let comparison: Bool
        let tokens: Int

        init(_ model: ModelProfile, comparison: Bool) {
            let artifact = LocalModelCatalog.artifacts[model.model]
            profile = model.id
            variant = model.model
            revision = artifact?.revision
            self.comparison = comparison
            let windows = HomeInference.observationWindows(requiredEvidence: comparison ? [1, 2] : [],
                                                            allowExtendedWindow: comparison)
            let maximum = artifact?.variant.contextLength ?? Int.max
            let configured = model.contextLength ?? artifact?.variant.defaultContextLength ?? maximum
            tokens = min(configured, maximum, windows.last ?? 0)
        }

        func matches(_ model: ModelProfile) -> Bool { self == Capacity(model, comparison: comparison) }
    }

    let device: UUID
    let item: HomeCandidate
    let model: ModelProfile
    var comparison: HomeQueuedCorrection?
    var hasComparison: Bool { comparison != nil }
    var evidence: [String] { comparison.map { [$0.original, $0.queued] } ?? item.evidence }

    static func next(in state: ServerState, model: ModelProfile, now: Date, excluding: Set<String>) -> Self? {
        guard let ledger = state.homeAgent, ledger.entries.contains(where: {
            $0.value.needsAssessment(model) && !excluding.contains($0.key)
        }) else { return nil }
        for device in state.app.devices {
            for item in state.homeCandidates(for: device.id, now: now) where
                (!item.evidence.isEmpty || item.hasQueuedCorrection) && !excluding.contains(item.version) {
                var work = Self(device: device.id, item: item, model: model)
                if item.hasQueuedCorrection {
                    guard item.kind == .waiting || item.kind == .approval,
                          let task = item.taskID, let index = state.homeRunOffset(task),
                          state.context.requests[task]?.deviceID == device.id else { continue }
                    let head = state.runs[index]
                    let queue = state.homeBlockedQueue(head, for: device.id)
                    guard let correction = state.homeQueuedCorrection(head, queue: queue) else { continue }
                    work.comparison = correction
                }
                if work.valid(in: state, now: now) { return work }
            }
        }
        return nil
    }

    // The host knows which live sources authorize each suggestion. Keep
    // these constraints out of the prompt and independently check the reply.
    var decision: HomeDecision {
        if hasComparison { return .queuedCorrection }
        return item.kind == .dependency ? .handoff : .connection
    }
    var requiredEvidence: Set<Int> { decision.requiredEvidence }
    var expectedReason: HomeAssessment.Reason { decision.expectedReason }

    func perform(in store: StateStore<ServerState>, assess: @Sendable () async throws -> HomeAssessment) async throws {
        let result: HomeAssessment
        do {
            result = try await assess()
        } catch HomeInferenceError.timeout {
            return try await recordLimit(in: store, timeout: true)
        } catch MLXRuntimeError.contextExceeded, ModelExecutionError.inputLimit, ModelExecutionError.outputLimit {
            // Greedy observation over the same records and weights cannot
            // repair a truncated result by retrying on a timer. A different
            // source version, model or effective capacity can be reassessed.
            return try await recordLimit(in: store, timeout: false)
        }
        try Task.checkCancellation()
        try await store.commitHomeObservation(self, result: result)
    }

    private func recordLimit(in store: StateStore<ServerState>, timeout: Bool) async throws {
        try Task.checkCancellation()
        let retry = try await store.update { state in
            try Task.checkCancellation()
            guard valid(in: state, now: .now) else { throw CancellationError() }
            let capacity = Capacity(model, comparison: hasComparison)
            if timeout, state.homeAgent?.entries[item.version]?.firstTimeout != capacity {
                state.homeAgent?.entries[item.version]?.firstTimeout = capacity
                return true
            }
            state.homeAgent?.entries[item.version]?.firstTimeout = nil
            state.homeAgent?.entries[item.version]?.capacityFailure = capacity
            return false
        }
        // Commit the first timeout before handing it to the ordinary backoff.
        if retry { throw HomeInferenceError.timeout }
    }

    func commit(_ result: HomeAssessment, in state: inout ServerState, now: Date) throws {
        guard valid(in: state, now: now) else { throw CancellationError() }
        state.homeAgent?.entries[item.version]?.firstTimeout = nil
        state.homeAgent?.entries[item.version]?.capacityFailure = nil
        state.homeAgent?.entries[item.version]?.assessedBy = model.id
        let suggested = result.reason == expectedReason &&
            Set(result.references) == Set(requiredEvidence.map { "E\($0)" })
        state.homeAgent?.entries[item.version]?.suggested = suggested
        // Only a positive change affects the device projection. Remember a
        // quiet verdict without forcing all paired clients to refresh.
        if suggested { state.revise() }
    }

    func valid(in state: ServerState, now: Date) -> Bool {
        guard let ledger = state.homeAgent, ledger.workspace == state.workspaceID,
              ledger.settings.suggestions, ledger.visible(item, now: now),
              let entry = ledger.entries[item.version], entry.needsAssessment(model),
              let selected = HomeInference.profile(ledger.settings.modelID, in: state.app),
              Capacity(model, comparison: hasComparison).matches(selected),
              !state.homeForegroundBusy else { return false }
        guard item.hasQueuedCorrection == hasComparison else { return false }
        return state.homeCandidates(for: device, now: now).contains(item)
    }
}

extension AidesService {
    func homeTick(now: Date) async throws {
        guard let due = await store.snapshot().homeAgent?.nextCheck, due <= now else { return }
        try await store.commitHomeTick(now: now)
    }
}

extension ServerState {
    /// A queued addition behind a waiting parent does not own the worker.
    var homeForegroundBusy: Bool {
        runs.contains { $0.status == .running } || claimableReply != nil
    }
}

/// In-memory deferrals for transient errors only.
/// Switching models or resolving the source invalidates a prior deferral.
struct HomeBackoff {
    private struct Delay {
        let model: UUID
        let until: Date
        let attempts: Int
    }
    private var delays = [String: Delay]()

    mutating func deferAttempt(_ version: String, model: UUID, now: Date, interrupted: Bool) {
        let prior = delays[version]
        let attempts = prior?.model == model ? (prior?.attempts ?? 0) + 1 : 1
        let seconds = interrupted ? [2, 10, 60, 300] : [60, 300, 600, 900]
        let delay = seconds[min(attempts, seconds.count) - 1]
        delays[version] = Delay(model: model, until: now.addingTimeInterval(Double(delay)), attempts: attempts)
    }

    mutating func retain(_ versions: Set<String>, model: UUID?) {
        delays = delays.filter { versions.contains($0.key) && $0.value.model == model }
    }

    func blocked(model: UUID, now: Date) -> Set<String> {
        Set(delays.compactMap { $0.value.model == model && $0.value.until > now ? $0.key : nil })
    }

    func next(after now: Date) -> Date? {
        delays.values.lazy.map(\.until).filter { $0 > now }.min()
    }
}
