import AidesCore
import Foundation

enum EcoN14b: ServiceAdapter {
    private static let origin = "https://api.nal.usda.gov"
    static let base = origin + "/fdc/v1"
    private static let quota = USDAQuota()

    private static func route(_ name: String, _ inputs: Set<String>) -> ServiceRoute {
        ServiceRoute(profile: "usda", operation: name, action: "read", origin: origin,
                     endpoint: .official(base), methods: ["token"], scopes: ["foods.read"],
                     callers: ["view"], inputs: inputs, requiresResource: false, uses: [.display])
    }

    static let routes = [route("search", ["query", "page"]), route("detail", ["fdcId"])]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal()
        guard session.route.profile == "usda", account.entry == "usda", account.declaration == "usda",
              account.origin == origin, account.method == "token", account.scopes.contains("foods.read"),
              session.request.caller == "view", session.request.selector == nil,
              try session.endpoint().url().absoluteString == base else { throw ComponentAdapterError.denied }
        let request = try USDARequest(operation: session.route.operation, input: session.request.input)
        return try await request.fetch(quota: quota) { path, query in
            try await session.send(.get, path: path, query: query, limit: 2 << 20)
        }
    }
}

/// FDC's quota is per IP. A second Area or another connection on the same
/// workspace host must not keep sending requests after exhaustion.
actor USDAQuota {
    private var resume: ContinuousClock.Instant?

    func waitSeconds() -> Int? {
        guard let resume, resume > .now else { return nil }
        return min(86_400, max(1, Int(ContinuousClock.now.duration(to: resume).components.seconds) + 1))
    }

    func observe(_ reply: ServiceResponse) {
        guard reply.status == 429 || reply.headers["x-ratelimit-remaining"].flatMap(Int.init) == 0 else { return }
        let duration = min(86_400, max(1, reply.retryAfter ?? 3_600))
        let next = ContinuousClock.now.advanced(by: .seconds(duration))
        if next > (resume ?? .now) { resume = next }
    }
}
