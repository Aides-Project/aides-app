import AidesCore
import Foundation

enum GroupS10b: ServiceAdapter {
    static let routes = HealthSelection.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        try session.route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard request.profile == "googlehealth", session.route.profile == "googlehealth",
              account.entry == "googlehealth", account.declaration == "googlehealth",
              request.operation["id"] == .string(session.route.operation), request.localModel == nil,
              !account.expired, account.method == "oauth", account.origin == HealthSelection.origin,
              account.endpoint == nil, !account.privateNetwork,
              try session.endpoint().url().absoluteString == HealthSelection.origin
        else { throw ComponentAdapterError.denied }
        let selection = try HealthSelection(operation: session.route.operation, input: request.input,
            caller: request.caller, selector: request.selector, settings: request.settings, subject: account.subject,
            scopes: account.scopes, grant: request.purposeGrant)
        let api = GoogleHealthAPI(selection: selection, generation: account.generation, backoff: .shared, check: {
            try session.route.requirePurposes(request.purposeGrant)
            try await session.check()
        }, get: { path, query, limit in
            try await session.send(.get, path: path, query: query, limit: limit)
        })
        return try await api.read()
    }
}

/// No health data, user identifiers or page tokens survive the invocation.
/// Keep a monotonic Retry-After deadline per random connection generation.
actor HealthBackoff {
    static let shared = HealthBackoff()
    private var deadlines: [UUID:ContinuousClock.Instant] = [:]

    func wait(_ generation: UUID, now: ContinuousClock.Instant = .now) -> Int? {
        deadlines = deadlines.filter { $0.value > now }
        guard let until = deadlines[generation] else { return nil }
        return Int((until - now).components.seconds) + 1
    }

    func pause(_ generation: UUID, seconds: Int) -> Int {
        let retry = max(1, min(seconds, 86_400))
        let deadline = ContinuousClock.now + .seconds(retry)
        deadlines[generation] = max(deadlines[generation] ?? deadline, deadline)
        return retry
    }
}

struct GoogleHealthAPI: Sendable {
    let selection: HealthSelection
    let generation: UUID
    let backoff: HealthBackoff
    let check: @Sendable () async throws -> Void
    let get: @Sendable ([String], [URLQueryItem], Int) async throws -> ServiceResponse

    func read() async throws -> CJ {
        let endpoint = try ServiceEndpoint(official: HealthSelection.origin)
        let initial = try endpoint.url(segments: selection.path, query: selection.query())
        var pages = ServicePagination(initial: initial, maxPages: 32)
        var points = [String:HealthPoint]()
        var cursor: String?
        var retry: Int?
        var status: String?
        var remaining = 16 << 20
        let deadline = ContinuousClock.now + .seconds(60)
        repeat {
            try Task.checkCancellation()
            try await check()
            if let seconds = await backoff.wait(generation) {
                retry = seconds
                status = points.isEmpty ? "rateLimited" : "partial"
                break
            }
            let limit = min(remaining, 4 << 20)
            guard limit > 0, ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
            let response: ServiceResponse
            do {
                response = try await get(selection.path, selection.query(cursor: cursor), limit)
            } catch let error as ServiceTransportError where error == .timeout || error == .connection {
                status = points.isEmpty ? "offline" : "partial"
                break
            }
            try Task.checkCancellation()
            try await check()
            if response.status == 429 || response.status == 503 {
                retry = await backoff.pause(generation, seconds: response.retryAfter ?? 60)
                status = points.isEmpty ? "rateLimited" : "partial"
                break
            }
            try response.requireSuccess()
            guard response.body.count <= limit else { throw ComponentAdapterError.limit }
            remaining -= response.body.count
            guard response.status == 200, OAuthStandardService.isJSON(response),
                  let body = try? ComponentJSONDocument.decode(response.body, path: "googlehealth", maxDepth: 32),
                  let keys = body.objectValue?.keys, Set(keys).isSubset(of: ["dataPoints","nextPageToken"]),
                  let values = (body["dataPoints"] ?? .array([])).arrayValue, values.count <= 25,
                  let next = (body["nextPageToken"] ?? .string("")).stringValue
            else { throw ComponentAdapterError.invalid }

            for value in values {
                if let point = try HealthPoint(value, selection: selection) {
                    try point.insert(into: &points)
                    guard points.count <= 512 else { throw ComponentAdapterError.limit }
                }
            }
            if next.isEmpty { break }
            guard next.wholeMatch(of: /[A-Za-z0-9_+=.-]{1,4096}/) != nil else { throw ServiceTransportError.pagination }
            try pages.advance(cursor: next)
            cursor = next
        } while true

        let items = points.values.sorted {
            $0.instant == $1.instant ? $0.id < $1.id : $0.instant < $1.instant
        }.map(\.item)
        var result: [String:CJ] = [
            "resource":.string(selection.metric.rawValue), "source":.string("Google Health"),
            "from":.string(selection.from), "to":.string(selection.to), "items":.array(items),
            "status":.string(status ?? (items.isEmpty ? "empty" : "ok"))
        ]
        if let retry { result["retryAfter"] = .int(retry) }
        try Task.checkCancellation()
        try await check()
        return .object(result)
    }
}
