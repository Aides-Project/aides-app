import AidesCore
import Foundation

struct TodoistThrottle: Error, Equatable {
    let seconds: Int
}

/// All Areas and callers sharing the same credential generation observe one
/// retry window. Never sleep or replay an action inside an approval.
actor TodoistBackoff {
    static let shared = TodoistBackoff()
    private var deadlines: [UUID: ContinuousClock.Instant] = [:]

    func check(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        guard let until = deadlines[generation] else { return }
        guard until > now else { deadlines[generation] = nil; return }
        let time = (until - now).components
        throw TodoistThrottle(seconds:Int(time.seconds) + (time.attoseconds == 0 ? 0 : 1))
    }

    func delay(_ generation: UUID, seconds: Int, now: ContinuousClock.Instant = .now) {
        deadlines = deadlines.filter { $0.value > now }
        let until = now + .seconds(min(86400,max(1,seconds)))
        deadlines[generation] = max(deadlines[generation] ?? now,until)
    }

    static func decode(_ response: ServiceResponse, emptyAllowed: Bool) throws -> CJ {
        if response.status == 429 {
            throw TodoistThrottle(seconds:min(86400,max(1,response.retryAfter ?? 60)))
        }
        try response.requireSuccess()
        if response.status == 204 && emptyAllowed && response.body.isEmpty { return .null }
        guard [200,201].contains(response.status), OAuthStandardService.isJSON(response),
              let json = try? ComponentJSONDocument.decode(response.body,path:"todoist"),
              json.objectValue != nil, json["error"] == nil, json["error_code"] == nil
        else { throw ComponentAdapterError.invalid }
        return json
    }
}
