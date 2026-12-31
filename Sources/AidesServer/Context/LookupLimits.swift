import AidesCore

/// Historic and explicitly bounded protocols retain their original ceilings.
/// Current ordinary turns budget each request at dispatch, not by lifetime count.
enum LookupLimits {
    static let callsPerRun = 3
    static let readsPerAttempt = 6
    static let batchSize = 1...3
    static let attemptDuration = Duration.seconds(35)
    static let callDuration = Duration.seconds(12)

    static func permitsCall(after count: Int) -> Bool { count >= 0 && count < Int.max }
    static func permitsRead(after count: Int) -> Bool { count >= 0 && count < Int.max }

    static func permitsProjectLookup(after consumed: Int, for pin: ContextRequest) -> Bool {
        pin.permitsContinuedPlanning && permitsCall(after: consumed)
    }
}
