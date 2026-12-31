import AidesCore
import Foundation
import Synchronization

/// One local inference only. Advancing this clock cannot extend a grant,
/// a pending user decision, an execution lease or a source I/O timeout.
final class LocalLookupWatch: Sendable {
    static let idle: Duration = .seconds(60)
    let clock: LookupClock
    private let expiry: Mutex<ContinuousClock.Instant>
    init(clock: LookupClock) {
        self.clock = clock
        expiry = Mutex(clock.now() + Self.idle)
    }

    var deadline: ContinuousClock.Instant { expiry.withLock { $0 } }

    func advanced() {
        let now = clock.now()
        expiry.withLock { end in
            // A late chunk must never revive a timed-out delivery.
            if now < end { end = max(end, now + Self.idle) }
        }
    }

    func waitForInactivity() async throws {
        while true {
            try Task.checkCancellation()
            let until = deadline
            try await clock.sleep(until)
            if clock.now() >= deadline { throw LookupTimedOut() }
        }
    }
}


/// Model requests are suggestions. Only server-observed changes count as evidence.
struct BatchObservation: Sendable {
    let answer: Bool
    let duplicateOnly: Bool
    let gained: Bool
    let adjusted: Bool
    let verified: Int
    let missing: Int
    var openDiscovery = false
    // A new, valid search can narrow the remaining work without verifying an
    // original. Never count a different spelling as a verified source.
    var narrowedSearch = false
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
    // A checkpoint can resume before or after the one format correction.
    // No rejected bytes or selected jobs are carried forward.
    enum TeamFeedback: String, Codable, Sendable { case pending, spent }
    var teamFeedback: TeamFeedback?
    // The rejected request and its target constraints are deliberately
    // transient. A checkpoint may remember the attempt, never replay it.
    var listFeedback: TeamFeedback?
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
        misses = facts.gained || (facts.openDiscovery && facts.narrowedSearch) ? 0 : misses + 1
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
