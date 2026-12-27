import AidesCore

/// Planning and handoff use the same limits, but handoff always recomputes
/// spent calls from durable state. Reads and elapsed time reset per attempt.
enum LookupLimits {
    static let callsPerRun = 3
    static let readsPerAttempt = 6
    static let batchSize = 1...3
    static let prefetchReads = readsPerAttempt - batchSize.upperBound
    static let attemptDuration = Duration.seconds(35)
    static let callDuration = Duration.seconds(12)

    static func permitsCall(after count: Int) -> Bool { (0..<callsPerRun).contains(count) }
    static func permitsRead(after count: Int) -> Bool { (0..<readsPerAttempt).contains(count) }

    /// Each selected analyst runs after project planning and needs one call.
    /// Use the durable count on every fragment request, including retries.
    static func permitsProjectLookup(after consumed: Int, for pin: ContextRequest) -> Bool {
        let workers = pin.selection?.analysisDocuments?.count ?? 0
        return permitsCall(after: consumed) && consumed < callsPerRun - workers
    }
}
