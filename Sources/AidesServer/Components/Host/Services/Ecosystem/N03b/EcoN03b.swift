import AidesCore
import Foundation

enum EcoN03b: ServiceAdapter {
    static let routes = [
        ServiceRoute(profile: "crossref", operation: "verifydoi", action: "read",
                     origin: "https://api.crossref.org", endpoint: .publicAPI("https://api.crossref.org"),
                     methods: [], scopes: [], callers: ["view", "agent"], inputs: ["doi"],
                     requiresResource: false, uses: [.display, .localModel])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        guard session.route.profile == "crossref", session.route.operation == "verifydoi",
              session.route.action == "read", session.route.callers.contains(session.request.caller),
              session.request.selector == nil, session.request.settings["connection"] == nil
        else { throw ComponentAdapterError.denied }
        let client = CrossrefClient(contact: ProcessInfo.processInfo.environment["AIDES_RESEARCH_CONTACT"]) { path, query in
            try await CrossrefGate.shared.perform {
                try await session.send(.get, path: path, query: query, headers: ["Accept": "application/json"],
                                       limit: CrossrefClient.limit)
            }
        }
        let result = try await client.lookup(session.request.input)
        guard try JSONEncoder.sortedComponent(result).count <= 32 << 10 else { throw ComponentAdapterError.limit }
        return result
    }
}

/// Public DOI lookups allow one concurrent request. Use one conservative
/// process-wide budget even when the project has enabled Crossref's polite pool.
actor CrossrefGate {
    static let shared = CrossrefGate()
    private var active = false
    private var next = ContinuousClock.now

    func perform(_ send: @Sendable () async throws -> ServiceResponse) async throws -> ServiceResponse {
        guard !active, next <= ContinuousClock.now + .seconds(1) else { throw CrossrefIssue.busy }
        active = true
        defer { active = false }
        try await Task.sleep(until: next, clock: .continuous)
        try Task.checkCancellation()
        next = ContinuousClock.now + .milliseconds(250)
        let response = try await send()
        if [429, 503].contains(response.status) {
            next = ContinuousClock.now + .seconds(max(5, min(86_400, response.retryAfter ?? 60)))
        }
        return response
    }
}

enum CrossrefIssue: Error { case busy }

struct CrossrefClient: Sendable {
    static let limit = 2 << 20
    let contact: String?
    let get: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse

    static func doi(_ input: String) throws -> String {
        guard input.utf8.count <= 256, input.utf8.allSatisfy({ (32...126).contains($0) })
        else { throw ComponentAdapterError.invalid }
        var raw = input.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["doi:", "https://doi.org/", "https://dx.doi.org/"] where raw.hasPrefix(prefix) {
            raw = String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        guard raw.wholeMatch(of: /10\.[0-9]{4,9}\/[a-z0-9._():+\/-]{1,200}/) != nil,
              !raw.components(separatedBy: "/").contains(where: { ["", ".", ".."].contains($0) })
        else { throw ComponentAdapterError.invalid }
        return raw
    }

    private func parameters() throws -> [URLQueryItem] {
        // The optional maintainer address never comes from the user or package.
        guard let contact, !contact.isEmpty else { return [] }
        guard contact.utf8.count <= 190, !contact.contains(".."),
              contact.wholeMatch(of: /[A-Za-z0-9_.+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) != nil,
              !contact.lowercased().contains("@example."),
              ![".test", ".invalid", ".example", ".localhost"].contains(where: contact.lowercased().hasSuffix)
        else { throw ComponentAdapterError.unavailable }
        return [.init(name: "mailto", value: contact)]
    }

    func lookup(_ input: CJ) async throws -> CJ {
        guard input.objectValue?.count == 1, let raw = input["doi"]?.stringValue
        else { throw ComponentAdapterError.invalid }
        let id = try Self.doi(raw)
        func result(_ status: String, row: CJ? = nil, retry: Int? = nil) -> CJ {
            var info: [String: CJ] = ["status": .string(status), "fetched": .string(Date.now.ISO8601Format())]
            if let retry { info["retryAfter"] = .int(retry) }
            return .object(["summary": .array([.object(info)]), "items": .array(row.map { [$0] } ?? [])])
        }
        try Task.checkCancellation()
        let response: ServiceResponse
        do {
            response = try await get(["works"] + id.components(separatedBy: "/"), parameters())
        } catch CrossrefIssue.busy { return result("rateLimited") }
        catch ServiceTransportError.timeout, ServiceTransportError.connection { return result("unavailable") }
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401, 403: throw ComponentAdapterError.denied
        case 404: return result("empty")
        case 429, 503:
            return result(response.status == 429 ? "rateLimited" : "unavailable",
                          retry: max(5, min(86_400, response.retryAfter ?? 60)))
        case 500...599, 408: return result("unavailable")
        default: throw ComponentAdapterError.failed
        }
        guard response.body.count <= Self.limit else { throw ComponentAdapterError.limit }
        guard let document = try? ComponentJSONDocument.decode(response.body, path: "Crossref", maxDepth: 20),
              document["status"] == .string("ok"), document["message-type"] == .string("work"),
              let work = document["message"], let returned = work["DOI"]?.stringValue,
              (try? Self.doi(returned)) == id else { throw ComponentAdapterError.invalid }
        var metadata = CrossrefMetadata(id: id, work: work)
        let row = try metadata.project()
        return result(metadata.partial ? "partial" : "ok", row: row)
    }
}
