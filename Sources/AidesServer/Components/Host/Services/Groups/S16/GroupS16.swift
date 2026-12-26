import AidesCore
import Foundation

actor SentryGate {
    static let shared = SentryGate()
    private var deadlines = [UUID:ContinuousClock.Instant]()

    func check(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        guard let deadline = deadlines[generation] else { return }
        guard deadline > now else { deadlines[generation] = nil; return }
        let remaining = (deadline - now).components
        throw SentryFailure(status: "rateLimited",
                            delay: Int(remaining.seconds) + (remaining.attoseconds == 0 ? 0 : 1))
    }

    func pause(_ generation: UUID, seconds: Int, now: ContinuousClock.Instant = .now) {
        deadlines = deadlines.filter { $0.value > now }
        deadlines[generation] = max(deadlines[generation] ?? now, now + .seconds(min(86400, max(1, seconds))))
    }
}

enum GroupS16: ServiceAdapter {
    static let routes = SentryScope.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try session.requireSelectedPurposes()
        let request = session.request, account = try session.principal(), route = session.route
        guard request.profile == "sentry", route.profile == "sentry", request.binding.entry == "sentry",
              account.entry == "sentry", account.declaration == "sentry", account.method == "token",
              !account.expired, !account.privateNetwork, account.endpoint == nil,
              account.installation.uuidString == request.binding.component, account.origin == SentryScope.origin,
              request.operation["connection"] == .string("sentry"), request.operation["id"] == .string(route.operation),
              request.conditional == nil, route.action == "read", request.action == "read",
              try session.endpoint().url().absoluteString == SentryScope.origin else { throw ComponentAdapterError.denied }
        let scope = try SentryScope(route.operation, input: request.input, selector: request.selector,
                                    settings: request.settings, caller: request.caller,
                                    scopes: account.scopes, subject: account.subject)
        let api = SentryRead(scope: scope, now: Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970))) { path, query in
            try session.requireSelectedPurposes()
            try await SentryGate.shared.check(account.generation)
            return try await session.send(.get, path: path, query: query, limit: 1 << 20, trailingSlash: true)
        }
        let result = try await run(api, generation: account.generation)
        try await session.check()
        try session.requireSelectedPurposes()
        return result
    }

    static func run(_ api: SentryRead, generation: UUID) async throws -> CJ {
        do {
            switch api.scope.operation {
            case "issues": return try await api.list()
            case "detail": return try await api.detail()
            case "trend": return try await api.trend()
            default: throw ComponentAdapterError.denied
            }
        } catch let failure as SentryFailure {
            if let delay = failure.delay {
                await SentryGate.shared.pause(generation, seconds: delay)
                return api.result(failure.status, fields: ["retryAfter": .int(delay)])
            }
            return api.result(failure.status)
        } catch let error as ServiceTransportError where [.timeout, .connection].contains(error) {
            return api.result("offline")
        }
    }
}
