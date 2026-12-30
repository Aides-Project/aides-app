import AidesCore
import Foundation

/// Model requests are suggestions. Only server-observed changes count as evidence.
struct BatchObservation: Sendable {
    let answer: Bool
    let duplicateOnly: Bool
    let gained: Bool
    let adjusted: Bool
    let verified: Int
    let missing: Int
    var openDiscovery = false
}

struct LookupClock: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    var sleep: @Sendable (ContinuousClock.Instant) async throws -> Void = {
        try await Task.sleep(until: $0, clock: .continuous)
    }
}

/// Pure decision state. It carries *no* source text, clock, call allowance or handles.
/// The authoritative budget comes from the current request and dispatch receipts.
struct AgentLoop: Codable, Sendable {
    /// The core knows only logical IDs and verified dependencies. Connectors
    /// own parameter validation, execution and the meaning of their receipts.
    struct Step: Equatable, Sendable {
        let id: UUID
        let requires: Set<UUID>
    }

    enum Action: Equatable {
        case lookup(until: ContinuousClock.Instant)
        case perform(UUID)
        case wait
        case answer
    }
    private(set) var misses = 0
    private(set) var finished = false
    private(set) var degraded = false
    private(set) var verified = 0
    private(set) var missing = 0

    func next(eligible: Bool, consumed: Int, reads: Int, now: ContinuousClock.Instant,
              deadline: ContinuousClock.Instant, steps: [Step] = [], completed: Set<UUID> = [],
              paused: Bool = false) -> Action {
        guard !paused, steps.count <= OperationLimits.steps,
              Set(steps.map(\.id)).count == steps.count, completed.isSubset(of: Set(steps.map(\.id))) else { return .wait }
        if completed.count != steps.count {
            guard let ready = steps.first(where: { !completed.contains($0.id) && $0.requires.isSubset(of: completed) })
            else { return .wait }
            return .perform(ready.id)
        }
        guard eligible, !finished, LookupLimits.permitsCall(after: consumed),
              LookupLimits.permitsRead(after: reads), now < deadline else { return .answer }
        return .lookup(until: min(deadline, now + LookupLimits.callDuration))
    }

    mutating func observe(_ facts: BatchObservation) -> TaskPhase {
        let hadGap = missing > 0
        verified = facts.verified
        missing = facts.missing
        if facts.answer {
            finished = true
            return missing > 0 ? .gap : .ready
        }
        misses = facts.gained ? 0 : misses + 1
        // A directory or locator is not evidence. Resolving that gap says
        // nothing about other targets in an open directory. Let the model
        // stop or use its remaining calls. Closed plans keep their old stop.
        finished = facts.duplicateOnly || misses >= 2 ||
            (hadGap && facts.gained && missing == 0 && !facts.openDiscovery)
        if facts.adjusted { return .adjusted }
        return missing > 0 || !facts.gained ? .gap : .verified
    }

    /// Only malformed output or an expired lookup may use the local fallback.
    mutating func beginFallback() -> Bool {
        guard !degraded && !finished else { return false }
        finished = true
        degraded = true
        return true
    }

    mutating func finish() { finished = true }
}
