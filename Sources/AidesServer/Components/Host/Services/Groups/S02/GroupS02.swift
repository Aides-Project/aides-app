import AidesCore
import Foundation

/// The Met Collection API. The user selects a department or search result
/// before requesting a detail. No implicit fan-out or bulk image ingestion.
enum GroupS02: ServiceAdapter {
    static let routes: [ServiceRoute] = [
        route("departments", []), route("search", MetSearch.inputs), route("object", ["objectID"]),
        route("searchagent", MetSearch.inputs), route("objectagent", ["objectID"])
    ]

    private static func route(_ operation: String, _ inputs: Set<String>) -> ServiceRoute {
        let agent = operation.hasSuffix("agent")
        return ServiceRoute(profile: "met", operation: operation, action: "read",
            origin: "https://collectionapi.metmuseum.org",
            endpoint: .publicAPI("https://collectionapi.metmuseum.org/public/collection"),
            methods: [], scopes: [], callers: agent ? ["agent"] : ["view"], inputs: inputs,
            requiresResource: false, uses: agent ? [.display, .localModel, .cloudModel] : [.display])
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try session.requireSelectedPurposes()
        let request = session.request
        guard let grant = request.purposeGrant, request.binding.entry == "met", request.binding.kind == .connector,
              session.route.profile == "met", request.profile == "met", request.action == "read",
              request.capability == "service", request.operation["id"] == .string(session.route.operation),
              request.operation["connection"] == nil, request.selector == nil,
              Set(request.operation["effects"]?.strings ?? []) == ["read", "outbound"]
        else { throw ComponentAdapterError.denied }
        let context = [request.binding.id.uuidString, request.device.uuidString, request.caller]
        let scope = context + grant.sources.sorted() + grant.allowed.map(\.rawValue).sorted()
        let query = try MetRequest(operation: session.route.operation, input: request.input,
                                   authority: scope, expires: grant.expiresAt)
        let result = try await query.run { path, items, limit in
            try await session.send(.get, path: path, query: items, limit: limit)
        }
        try session.requireSelectedPurposes()
        try await session.check()
        return result
    }
}

struct MetRequest: Sendable {
    let agent: Bool
    private let path: [String]
    private let search: MetSearch?
    private let objectID: String?

    init(operation: String, input: CJ, authority: [String], expires: Date) throws {
        agent = operation.hasSuffix("agent")
        switch operation {
        case "search", "searchagent":
            search = try MetSearch(input: input, authority: authority + [operation], expires: expires)
            path = ["v1.1", "search"]
            objectID = nil
        case "departments":
            guard input == .object([:]) else { throw ComponentAdapterError.invalid }
            path = ["v1", "departments"]
            search = nil
            objectID = nil
        case "object", "objectagent":
            guard input.objectValue?.count == 1, let id = input["objectID"]?.stringValue,
                  id.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil else { throw ComponentAdapterError.invalid }
            path = ["v1", "objects", id]
            search = nil
            objectID = id
        default: throw ComponentAdapterError.denied
        }
    }

    func run(read: @Sendable ([String], [URLQueryItem], Int) async throws -> ServiceResponse) async throws -> CJ {
        try Task.checkCancellation()
        let limit = objectID == nil ? 256 << 10 : 2 << 20
        let response: ServiceResponse
        do {
            response = try await read(path, search?.query ?? [], limit)
        } catch ServiceTransportError.timeout { return result("timeout") }
          catch ServiceTransportError.connection { return result("offline") }
          catch ServiceTransportError.redirect { return result("unavailable") }
          catch ComponentAdapterError.unavailable { return result("unavailable") }
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401, 403: throw ComponentAdapterError.denied
        case 404: return result("missing")
        case 408, 504: return result("timeout")
        case 429, 503:
            let delay = min(253_402_300_799, max(5, response.retryAfter ?? 5))
            return result("rateLimited", info: ["retryAfter": .number(Double(delay))])
        case 500...599: return result("unavailable")
        default: throw ComponentAdapterError.invalid
        }
        guard response.body.count <= limit else { throw ComponentAdapterError.limit }
        let raw = try ComponentJSONDocument.decode(response.body, path: "met",
            unsignedIntegersOnly: search != nil, unsignedNumberKeys: ["objectID", "departmentId", "total"])
        guard raw["error"] == nil, raw["errors"] == nil else { throw ComponentAdapterError.invalid }
        if let search {
            let (status, rows, info) = try search.project(raw)
            return result(status, rows: rows, info: info)
        }
        if let objectID {
            let item = try detail(raw, expected: objectID)
            return result(item["metadataDate"] == .string("") ? "partial" : "ok", rows: [item])
        }
        guard let departments = raw["departments"]?.arrayValue, departments.count <= 128 else {
            throw ComponentAdapterError.invalid
        }
        var seen = Set<Int>()
        let rows = try departments.map { row -> CJ in
            guard let id = row["departmentId"]?.intValue, (1...9999).contains(id), seen.insert(id).inserted,
                  let name = row["displayName"]?.stringValue, name.utf8.count <= 256,
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ComponentAdapterError.invalid }
            return .object(["departmentId": .string(String(id)), "displayName": .string(name)])
        }
        return result(rows.isEmpty ? "empty" : "ok", rows: rows)
    }

    private func result(_ status: String, rows: [CJ] = [], info: [String: CJ] = [:]) -> CJ {
        var data = info
        data["source"] = .string("met")
        data["language"] = .string("en")
        data["status"] = .string(status)
        data["fetched"] = .string(Date.now.ISO8601Format())
        if !agent {
            data["summary"] = .array([.object(data)])
            if status == "ok", objectID != nil, let row = rows.first {
                data["favoriteTitle"] = row["title"] == .string("") ? row["objectID"] : row["title"]
                data["favoriteID"] = row["objectID"]
                data["favoriteRevision"] = row["metadataDate"]
                data["favoriteURL"] = row["objectURL"]
                data["favoriteCitation"] = row["citation"]
            }
        }
        data["items"] = .array(rows)
        return .object(data)
    }
}
