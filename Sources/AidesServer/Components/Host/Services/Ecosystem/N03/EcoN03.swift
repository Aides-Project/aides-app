import AidesCore
import Foundation

enum EcoN03: ServiceAdapter {
    static let fields: Set<String> = ["mode", "query", "author", "year", "since", "until", "doi"]
    static let origin = "https://api.openalex.org"
    static let routes = [
        ServiceRoute(profile: "openalex", operation: "authors", action: "read", origin: origin,
                     endpoint: .publicAPI("https://api.openalex.org"), methods: [], scopes: [],
                     callers: ["view", "agent"], inputs: ["query"], requiresResource: false, uses: [.display, .localModel]),
        ServiceRoute(profile: "openalex", operation: "works", action: "read", origin: origin,
                     endpoint: .publicAPI("https://api.openalex.org"), methods: [], scopes: [],
                     callers: ["view", "agent"], inputs: fields, requiresResource: false, uses: [.display, .localModel]),
        ServiceRoute(profile: "openalex", operation: "cursor", action: "read", origin: origin,
                     endpoint: .official(origin), methods: ["token"], scopes: ["works.read"],
                     callers: ["view", "agent"], inputs: fields.union(["cursor"]), requiresResource: false,
                     uses: [.display, .localModel]),
        ServiceRoute(profile: "openalex", operation: "latest", action: "read", origin: origin,
                     endpoint: .publicAPI("https://api.openalex.org"), methods: [], scopes: [],
                     callers: ["widget"], inputs: [], requiresResource: false, uses: [.display])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, operation = session.route.operation
        guard request.binding.entry == "openalex", request.selector == nil,
              session.route.callers.contains(request.caller), request.action == "read"
        else { throw ComponentAdapterError.denied }
        var input = request.input
        let generation: UUID?
        if operation == "cursor" {
            let account = try session.principal()
            guard account.origin == origin, account.declaration == "openalex", account.entry == "openalex",
                  account.method == "token", account.scopes.contains("works.read")
            else { throw ComponentAdapterError.denied }
            generation = account.generation
        } else {
            guard request.operation["connection"] == nil else { throw ComponentAdapterError.denied }
            generation = nil
        }
        if operation == "latest" {
            guard let topic = request.settings["configuration"]?["topic"]?.stringValue,
                  !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return OpenAlex.result([], status: "unconfigured") }
            input = .object(["query": .string(topic), "until": .string(String(Date.now.ISO8601Format().prefix(10)))])
        }
        let api = OpenAlex { endpoint, query in
            try await OpenAlexPacing.shared.take(generation)
            let response = try await session.send(.get, path: [endpoint], query: query)
            if response.status == 429 {
                await OpenAlexPacing.shared.pause(generation, seconds: response.retryAfter ?? 60)
            }
            return response
        }
        do {
            return try await api.run(input, operation: operation, compact: request.caller == "agent")
        } catch OpenAlexIssue.quota(let seconds) {
            return OpenAlex.result([], status: "rateLimited", retry: seconds)
        } catch OpenAlexIssue.unavailable {
            return OpenAlex.result([], status: "unavailable")
        } catch let error as ServiceTransportError where [.timeout, .connection].contains(error) {
            return OpenAlex.result([], status: error == .timeout ? "timeout" : "offline")
        }
    }
}

private actor OpenAlexPacing {
    static let shared = OpenAlexPacing()
    private var next: ContinuousClock.Instant = .now
    private var until = [UUID?:ContinuousClock.Instant]()

    func take(_ generation: UUID?) async throws {
        // Conservative ceiling even for anonymous complex Boolean searches.
        let start = max(ContinuousClock.now, next)
        guard start <= ContinuousClock.now + .seconds(4) else { throw OpenAlexIssue.quota(5) }
        next = start + .seconds(1)
        try await Task.sleep(until: start, clock: .continuous)
        try Task.checkCancellation()
        let now = ContinuousClock.now
        if let limit = until[generation], limit > now {
            throw OpenAlexIssue.quota(Int((limit - now).components.seconds) + 1)
        }
    }

    func pause(_ generation: UUID?, seconds: Int) {
        let now = ContinuousClock.now
        until = until.filter { $0.value > now }
        until[generation] = max(until[generation] ?? now, now + .seconds(min(86_400, max(1, seconds))))
    }
}
