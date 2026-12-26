import AidesCore
import Foundation

enum PolarSleep {
    static func night(_ row: CJ, date: String) throws -> CJ? {
        guard row["sleepDate"] == .string(date) else { throw ComponentAdapterError.invalid }
        guard let graph = row["sleepResult"]?["hypnogram"] else { return nil }
        guard let start = graph["sleepStart"]?.stringValue, let end = graph["sleepEnd"]?.stringValue
        else { throw ComponentAdapterError.invalid }
        let elapsed = try PolarTime.timestamp(end, offsetRequired: true)
            .timeIntervalSince(PolarTime.timestamp(start, offsetRequired: true))
        guard elapsed >= 1, elapsed <= 172_800 else { throw ComponentAdapterError.invalid }
        var result: [String:CJ] = [
            "id": .string(date), "date": .string(date), "start": .string(start), "end": .string(end),
            "spanSeconds": .int(Int(elapsed.rounded()))
        ]
        // Polar's hypnogram offsets describe trimming, not UTC offsets.
        for key in ["startOffsetSeconds","endOffsetSeconds"] {
            let name = "sleep" + key.prefix(1).uppercased() + key.dropFirst()
            if let value = graph[name] {
                guard let offset = value.intValue, Int32(exactly: offset) != nil
                else { throw ComponentAdapterError.invalid }
                result[key] = .int(offset)
            }
        }
        if graph["batteryRanOut"] != .bool(true),
           let states = graph["sleepStateChanges"]?.arrayValue, let seconds = asleep(states, elapsed: elapsed) {
            result["asleepSeconds"] = .int(seconds)
        }
        return .object(result)
    }

    /// No guessed first stage. Incomplete evidence leaves asleepSeconds
    /// absent, even if the clock span is available.
    private static func asleep(_ changes: [CJ], elapsed: Double) -> Int? {
        guard (1...8192).contains(changes.count) else { return nil }
        var previous = -1.0, sleeping = false, seconds = 0.0
        for change in changes {
            guard let text = change["offsetFromStart"]?.stringValue,
                  text.wholeMatch(of: /[0-9]{1,6}(?:\.[0-9]{1,9})?s/) != nil,
                  let offset = Double(text.dropLast()), offset <= elapsed, offset > previous,
                  previous >= 0 || offset == 0 else { return nil }
            if sleeping { seconds += offset - previous }
            previous = offset
            switch change["newState"]?.stringValue {
            case "SLEEP_STATE_REM", "SLEEP_STATE_NON_REM1", "SLEEP_STATE_NON_REM2", "SLEEP_STATE_NON_REM3":
                sleeping = true
            case "SLEEP_STATE_WAKE": sleeping = false
            default: return nil
            }
        }
        if sleeping { seconds += elapsed - previous }
        return Int(seconds.rounded())
    }
}
