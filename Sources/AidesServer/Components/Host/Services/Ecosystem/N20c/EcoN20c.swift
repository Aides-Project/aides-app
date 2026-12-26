import AidesCore
import Foundation

enum EcoN20c: ServiceAdapter {
    static let routes = [
        ServiceRoute(profile: "openlibrary", operation: "lookup", action: "read",
                     origin: "https://openlibrary.org", endpoint: .publicAPI("https://openlibrary.org"),
                     methods: [], scopes: [], callers: ["view"], inputs: OpenLibraryQuery.inputs,
                     requiresResource: false, uses: [.display])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        guard session.route.profile == "openlibrary", session.route.operation == "lookup",
              request.binding.entry == "openlibrary", request.action == "read", request.caller == "view",
              request.selector == nil, request.operation["connection"] == nil, request.settings["connection"] == nil
        else { throw ComponentAdapterError.denied }
        let client = OpenLibraryClient(contact: ProcessInfo.processInfo.environment["AIDES_OPENLIBRARY_CONTACT"]) { query, headers in
            try await OpenLibraryBudget.shared.send {
                try await session.send(.get, path: query.path, query: query.parameters,
                                       headers: headers, limit: OpenLibraryClient.limit)
            }
        }
        let result = try await client.lookup(request.input)
        try await session.check()
        return result
    }
}

/// Shared by all devices and workspaces. Count from completion, even on a
/// failed read. A provider cooldown survives rebinding. No automatic replay.
actor OpenLibraryBudget {
    static let shared = OpenLibraryBudget()
    private var busy = false
    private var next = ContinuousClock.now
    private var cooldown = ContinuousClock.now
    struct Wait: Error { let seconds: Int }

    static func delay(_ response: ServiceResponse) -> Int {
        max(1, min(86_400, response.retryAfter ?? 60))
    }

    func send(_ perform: @Sendable () async throws -> ServiceResponse) async throws -> ServiceResponse {
        try Task.checkCancellation()
        if cooldown > .now {
            throw Wait(seconds: Int(ContinuousClock.now.duration(to: cooldown).components.seconds) + 1)
        }
        guard !busy else { throw Wait(seconds: 1) }
        busy = true
        defer { busy = false; next = .now + .seconds(1) }
        if next > .now { try await Task.sleep(until: next, clock: .continuous) }
        try Task.checkCancellation()
        let response = try await perform()
        if [429, 503].contains(response.status) {
            cooldown = .now + .seconds(Self.delay(response))
        }
        return response
    }
}

struct OpenLibraryClient: Sendable {
    static let limit = 1 << 20
    let contact: String?
    let get: @Sendable (OpenLibraryQuery, [String: String]) async throws -> ServiceResponse

    static func identity(_ contact: String?) throws -> String {
        let name = "Aides/Books"
        guard let contact, !contact.isEmpty else { return name }
        guard contact.utf8.count <= 190, !contact.contains(".."),
              contact.wholeMatch(of: /[A-Za-z0-9_+-][A-Za-z0-9_.+-]*@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/) != nil,
              !contact.lowercased().contains("@example."),
              ![".test", ".invalid", ".example", ".localhost"].contains(where: contact.lowercased().hasSuffix)
        else { throw ComponentAdapterError.unavailable }
        return name + " (" + contact + ")"
    }

    func lookup(_ input: CJ) async throws -> CJ {
        let query = try OpenLibraryQuery(input)
        var page = OpenLibraryPage(query)
        let headers = ["Accept": "application/json", "User-Agent": try Self.identity(contact)]
        try Task.checkCancellation()
        let response: ServiceResponse
        do { response = try await get(query, headers) }
        catch let wait as OpenLibraryBudget.Wait { return page.result("rateLimited", retry: wait.seconds) }
        catch ServiceTransportError.timeout, ServiceTransportError.connection { return page.result("unavailable") }
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401, 403: throw ComponentAdapterError.denied
        case 404: return page.result("empty")
        case 429, 503:
            return page.result(response.status == 429 ? "rateLimited" : "unavailable", retry: OpenLibraryBudget.delay(response))
        case 408, 500...599: return page.result("unavailable")
        default: throw ComponentAdapterError.failed
        }
        guard response.body.count <= Self.limit else { throw ComponentAdapterError.limit }
        guard response.headers["content-type"]?.split(separator: ";").first?.lowercased() == "application/json",
              response.headers["content-encoding"]?.lowercased() ?? "identity" == "identity"
        else { throw ComponentAdapterError.invalid }
        let result = try page.project(response.body)
        guard try JSONEncoder.sortedComponent(result).count <= 32 << 10 else { throw ComponentAdapterError.limit }
        return result
    }
}
