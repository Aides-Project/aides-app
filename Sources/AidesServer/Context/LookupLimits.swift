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
}
