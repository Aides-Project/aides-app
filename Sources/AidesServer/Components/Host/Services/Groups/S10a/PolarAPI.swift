import AidesCore
import Foundation

/// AccessLink v4 budgets apply per client, not per member. Retain only
/// aggregate request counts and a monotonic server backoff, never readings.
actor PolarBudget {
    static let shared = PolarBudget()
    struct Wait: Error { let seconds: Int }
    private var resume: ContinuousClock.Instant?
    private var minutes: [(start: ContinuousClock.Instant, count: Int)] = []

    func reserve(now: ContinuousClock.Instant = .now) throws {
        if let resume, now < resume {
            throw Wait(seconds: Int((resume - now).components.seconds) + 1)
        }
        resume = nil
        minutes.removeAll { $0.start + .seconds(86_460) <= now }
        let recent = minutes.lazy.filter { $0.start + .seconds(960) > now }
        guard recent.reduce(0, { $0 + $1.count }) < 3_000,
              minutes.reduce(0, { $0 + $1.count }) < 100_000 else { throw Wait(seconds: 60) }
        if let last = minutes.last, now < last.start + .seconds(60) {
            minutes[minutes.count - 1].count += 1
        } else { minutes.append((now, 1)) }
    }

    func pause(seconds: Int, now: ContinuousClock.Instant = .now) throws -> Never {
        let retry = max(1, min(86_400, seconds))
        resume = max(resume ?? now, now + .seconds(retry))
        throw Wait(seconds: retry)
    }
}

struct PolarAPI: Sendable {
    let selection: PolarSelection
    let budget: PolarBudget
    let check: @Sendable () async throws -> Void
    let get: @Sendable ([String], [URLQueryItem], Int) async throws -> ServiceResponse

    func read() async throws -> CJ {
        var items = [CJ](), partial = false
        var status: String?
        var retry: Int?
        do {
            if selection.metric == "sleep" {
                let days = selection.days
                for first in stride(from: 0, to: days.count - 1, by: 30) {
                    let last = min(first + 30, days.count - 1)
                    let rows = try await fetch(days[first], days[last])
                    guard rows.count <= 256 else { throw ComponentAdapterError.limit }
                    var available = Set<String>()
                    for row in rows {
                        guard let date = row["sleepDate"]?.stringValue, days[first..<last].contains(date)
                        else { throw ComponentAdapterError.invalid }
                        available.insert(date)
                    }
                    for index in first..<last where available.contains(days[index]) {
                        let details = try await fetch(days[index], days[index + 1], detail: true)
                        guard details.count <= 1 else { throw ComponentAdapterError.invalid }
                        if let row = details.first, let value = try PolarSleep.night(row, date: days[index]) {
                            items.append(value)
                        } else { partial = true }
                    }
                }
            } else {
                let rows = try await fetch(selection.from, selection.to)
                items = try PolarTraining.sessions(rows, selection: selection)
            }
        } catch let wait as PolarBudget.Wait {
            retry = wait.seconds
            status = items.isEmpty ? "rateLimited" : "partial"
        } catch let failure as ServiceTransportError where failure == .connection || failure == .timeout {
            status = items.isEmpty ? "offline" : "partial"
        }
        try Task.checkCancellation()
        try await check()
        var result: [String:CJ] = [
            "status": .string(status ?? (partial ? "partial" : items.isEmpty ? "empty" : "ok")),
            "source": .string("Polar"), "resource": .string(selection.metric), "items": .array(items),
            "from": .string(selection.from), "to": .string(selection.to)
        ]
        if let retry { result["retryAfter"] = .int(retry) }
        return .object(result)
    }

    private func fetch(_ from: String, _ to: String, detail: Bool = false) async throws -> [CJ] {
        let sleep = selection.metric == "sleep"
        let path = sleep ? ["sleeps"] : ["training-sessions","list"]
        var query = [URLQueryItem(name:"from",value:from), URLQueryItem(name:"to",value:to)]
        if detail { query.append(URLQueryItem(name:"features",value:"sleep-result")) }
        try Task.checkCancellation()
        try await check()
        try await budget.reserve()
        let limit = sleep ? (detail ? 1 << 20 : 64 << 10) : 2 << 20
        let response = try await get(path, query, limit)
        try Task.checkCancellation()
        try await check()
        if response.status == 429 || response.status == 503 {
            try await budget.pause(seconds: response.retryAfter ?? (response.status == 429 ? 900 : 60))
        }
        try response.requireSuccess()
        guard response.status == 200, response.body.count <= limit, OAuthStandardService.isJSON(response),
              let json = try? ComponentJSONDocument.decode(response.body, path:"polar"),
              json["error"] == nil, json["errors"] == nil,
              let values = json[sleep ? "nightSleeps" : "trainingSessions"]?.arrayValue
        else { throw ComponentAdapterError.invalid }
        return values
    }
}
