import AidesCore
import Foundation

enum EcoN03c: ServiceAdapter {
    static let origin = "https://eutils.ncbi.nlm.nih.gov"
    static let routes = [
        ServiceRoute(profile: "pubmed", operation: "pmids", action: "read", origin: origin,
                     endpoint: .publicAPI("https://eutils.ncbi.nlm.nih.gov/entrez/eutils"),
                     methods: [], scopes: [], callers: ["view","agent"], inputs: ["query","offset"],
                     requiresResource: false, uses: [.display,.localModel]),
        ServiceRoute(profile: "pubmed", operation: "keyedpmids", action: "read", origin: origin,
                     endpoint: .official(origin + "/entrez/eutils"),
                     methods: ["token"], scopes: ["pubmed.read"], callers: ["view","agent"],
                     inputs: ["query","offset"], requiresResource: false, uses: [.display,.localModel])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        guard request.binding.entry == "pubmed", request.selector == nil, request.action == "read",
              session.route.callers.contains(request.caller),
              request.caller != "agent" || request.localModel == true else { throw ComponentAdapterError.denied }
        let lane: PubMedLane
        switch session.route.operation {
        case "pmids":
            guard request.operation["connection"] == nil else { throw ComponentAdapterError.denied }
            lane = .publicIP
        case "keyedpmids":
            let account = try session.principal()
            guard request.operation["connection"] == .string("pubmed"), account.origin == origin,
                  account.entry == "pubmed", account.declaration == "pubmed",
                  account.method == "token", account.scopes.contains("pubmed.read")
            else { throw ComponentAdapterError.denied }
            lane = .keyed
        default: throw ComponentAdapterError.denied
        }
        // The project operator supplies its registered address, never the user's account email.
        let client = PubMed(contact: ProcessInfo.processInfo.environment["AIDES_PUBMED_CONTACT"]) { path, query, limit in
            try await lane.perform {
                try await session.send(.get, path: [path], query: query, headers: ["Accept":"application/json"], limit: limit)
            }
        }
        let result = try await client.search(request.input, compact: request.caller == "agent")
        try await session.check()
        return result
    }
}

/// All devices using this host share a public-IP budget. Pool all keys on a
/// second lane so rebinding the same key cannot obtain a second allowance.
actor PubMedLane {
    static let publicIP = PubMedLane(interval: .milliseconds(350))
    static let keyed = PubMedLane(interval: .milliseconds(110))

    private let interval: Duration
    private var busy = false
    private var next = ContinuousClock.now
    private var retry = ContinuousClock.now

    init(interval: Duration) { self.interval = interval }

    func perform(_ send: @Sendable () async throws -> ServiceResponse) async throws -> ServiceResponse {
        try Task.checkCancellation()
        guard !busy, retry <= .now else { throw PubMed.Failure.rateLimited }
        busy = true
        defer {
            busy = false
            next = .now.advanced(by: interval)
        }
        if next > .now { try await Task.sleep(until: next, clock: .continuous) }
        try Task.checkCancellation()
        let response = try await send()
        if response.status == 429 || response.status == 503 {
            retry = .now.advanced(by: .seconds(max(60, min(86_400, response.retryAfter ?? 0))))
        }
        return response
    }
}
