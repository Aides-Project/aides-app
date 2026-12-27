import AidesCore
import Foundation

/// The selected account and project IDs are the authorization boundary. Names,
/// default teams and deployment URLs never participate in routing.
enum VercelService: ServiceAdapter {
    static var installed: OAuthProvider? { try? VercelOAuth.profile(VercelOAuth.reviewed) }
    static var routes: [ServiceRoute] {
        guard let provider = installed else { return [] }
        // Initial approval covers interactive reads only. The synthetic
        // dispatch suite separately exercises broader, unapproved callers.
        return readRoutes.compactMap { route in
            guard route.callers.contains("view"), route.scopes.isSubset(of:provider.scopes) else { return nil }
            return ServiceRoute(profile:route.profile, operation:route.operation, action:route.action,
                origin:route.origin, endpoint:route.endpoint, methods:["oauth"], scopes:route.scopes,
                callers:["view"], inputs:route.inputs.subtracting(route.operation == "domains" ? ["cursor"] : []))
        }
    }

    static let origin = ComponentOAuthService.vercel.origin

    static func route(_ name: String, _ scopes: Set<String> = [], inputs: Set<String> = [],
                      callers: Set<String> = ["view", "agent"]) -> ServiceRoute {
        ServiceRoute(profile: "vercel", operation: name, action: name == "refresh" ? "refresh" : "read",
                     origin: origin, endpoint: .official(origin), methods: ["oauth"],
                     scopes: scopes.union(["project.read"]), callers: callers, inputs: inputs.union(["resource"]))
    }

    static let readRoutes = [
        route("project"),
        route("domains", ["domains.read"], inputs: ["cursor"]),
        route("deployments", ["deployments.read"], inputs: ["environment", "days", "state", "cursor"],
              callers: ["view", "agent", "widget"]),
        route("events", ["deployments.read", "events.read"], inputs: ["id"]),
        route("refresh", ["deployments.read"], callers: ["automation"])
    ]

    @discardableResult
    static func validateBinding(_ fields: CJ, account: HostAccount) throws -> VercelSelection {
        guard account.entry == "vercel", account.method == "oauth", VercelOAuth.validUser(account.subject),
              let resources = fields["resources"]?.arrayValue, resources.count == 1,
              let raw = resources[0].stringValue, let selected = VercelSelection(raw),
              let operations = fields["operations"]?.arrayValue, !operations.isEmpty,
              Set(operations.compactMap(\.stringValue)).count == operations.count,
              selected.domain == nil || account.scopes.contains("domains.read"),
              operations.allSatisfy({ operation in
                  guard let id = operation.stringValue, let route = routes.first(where:{ $0.operation == id })
                  else { return false }
                  return route.scopes.isSubset(of:account.scopes) && (id != "domains" || selected.domain != nil)
              }) else { throw ComponentAdapterError.denied }
        return selected
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        guard installed != nil, try session.principal().method == "oauth" else {
            throw ComponentAdapterError.unavailable
        }
        return try await read(session)
    }

    static func read(_ session: ServiceSession) async throws -> CJ {
        let api = try VercelAPI(session)
        do {
            let project = try await api.project()
            switch session.route.operation {
            case "project":
                let item: CJ = .object(["id": .string(api.id), "name": .string(project),
                                         "title": .string(project), "detail": .string(api.resource)])
                return api.result([item], project: project)
            case "domains": return try await api.domains(project)
            case "deployments": return try await api.deployments(project)
            case "events": return try await api.events(project)
            case "refresh": return try await api.refresh(project)
            default: throw ComponentAdapterError.denied
            }
        } catch let issue as VercelIssue {
            guard session.route.action == "read" else {
                throw issue.status == "restricted" ? ComponentAdapterError.denied : ComponentAdapterError.unavailable
            }
            let fields = issue.retry.map { ["retryAfter": CJ.int($0)] } ?? [:]
            return api.result([], project: "", status: issue.status, fields: fields)
        }
    }
}

private struct VercelIssue: Error {
    let status: String
    var retry: Int?
}

struct VercelAPI: Sendable {
    let session: ServiceSession
    let subject: String
    let selection: VercelSelection?
    let resource: String
    let id: String
    let input: CJ
    let now = Date()

    init(_ session: ServiceSession) throws {
        let account = try session.principal()
        let input = session.request.input
        guard let selector = session.request.selector,
              input["resource"].map({ $0 == .string(selector) }) ?? true,
              input.objectValue?.values.allSatisfy({ $0.stringValue != nil }) == true
        else { throw ComponentAdapterError.denied }
        self.session = session
        self.input = input
        resource = selector
        if account.method == "oauth" {
            guard account.declaration == "vercel" else { throw ComponentAdapterError.denied }
            let fields = session.request.settings
            let target = try VercelService.validateBinding(fields,account:account)
            guard fields["resources"] == .array([.string(selector)]),
                  fields["operations"]?.strings.contains(session.route.operation) == true,
                  session.request.caller == "view" else { throw ComponentAdapterError.denied }
            selection = target
            subject = target.team
            id = target.project
        } else {
            #if DEBUG
            // The injected diagnostic adapter owns only a synthetic principal
            // and can never send its fixture token outside the loopback peer.
            guard session.transport.isLoopbackTest, account.method == "token",
                  account.entry == "source", account.declaration == "vercelfixture",
                  account.origin == "https://vercel.invalid",
                  try session.endpoint().authority == "vercel.invalid",
                  account.subject.wholeMatch(of: /(?:team_)?[A-Za-z0-9]{1,96}/) != nil,
                  selector.hasPrefix(account.subject + "/") else { throw ComponentAdapterError.denied }
            let project = String(selector.dropFirst(account.subject.count + 1))
            guard project.wholeMatch(of: /prj_[A-Za-z0-9]{1,96}/) != nil else { throw ComponentAdapterError.denied }
            selection = nil
            subject = account.subject
            id = project
            #else
            throw ComponentAdapterError.denied
            #endif
        }
    }

    func result(_ rows: [CJ], project: String, status: String? = nil, fields: [String: CJ] = [:]) -> CJ {
        var output = fields
        // Both the result and the view summary use this exact package schema enum.
        output["source"] = .string("Vercel · " + session.route.operation)
        output["resource"] = .string(resource)
        output["project"] = .string(project)
        output["asOf"] = .string(now.ISO8601Format())
        output["status"] = .string(status ?? (rows.isEmpty ? "empty" : "ok"))
        output["items"] = .array(rows)
        if session.request.caller == "view" {
            output["summary"] = .array([.object(output.filter { $0.key != "items" })])
        }
        return .object(output)
    }

    func get(_ path: [String], query: [URLQueryItem] = [], array: Bool = false) async throws -> CJ {
        let team: [URLQueryItem] = path != ["v2","teams",subject] && subject.hasPrefix("team_") ? [.init(name: "teamId", value: subject)] : []
        let response: ServiceResponse
        do {
            response = try await session.send(.get, path: path, query: query + team,
                                              headers: ["accept": "application/json"],
                                              limit: array ? 256 << 10 : 2 << 20)
        } catch ServiceTransportError.connection { throw VercelIssue(status: "offline") }
          catch ServiceTransportError.timeout { throw VercelIssue(status: "offline") }
        switch response.status {
        case 200: break
        case 401, 403: throw VercelIssue(status: "restricted")
        case 429: throw VercelIssue(status: "rateLimited", retry: response.retryAfter)
        default: throw VercelIssue(status: "unavailable", retry: response.retryAfter)
        }
        // ComponentJSONDocument requires an object root. Wrap arrays so the same
        // duplicate-key and nesting checks apply to event payloads.
        let bytes = array ? Data(#"{"items":"#.utf8) + response.body + Data("}".utf8) : response.body
        guard let body = try? ComponentJSONDocument.decode(bytes, path: "vercel"),
              body["error"] == nil, !array || (body.objectValue?.count == 1 && body["items"]?.arrayValue != nil)
        else { throw ComponentAdapterError.invalid }
        return body
    }

    func project() async throws -> String {
        if let selection {
            let user = try session.principal().subject
            let team = try await get(["v2","teams",selection.team])
            guard team["id"] == .string(selection.team), team["membership"]?["confirmed"] == .bool(true),
                  team["membership"]?["uid"].map({ $0 == .string(user) }) ?? true
            else { throw ComponentAdapterError.denied }
        }
        let record = try await get(["v9", "projects", id])
        guard record["id"] == .string(id), record["accountId"] == .string(subject),
              let name = record["name"]?.stringValue,
              name.wholeMatch(of: /[a-z0-9._-]{1,100}/) != nil else { throw ComponentAdapterError.denied }
        return name
    }

    var milliseconds: Int { Int(now.timeIntervalSince1970 * 1000) }

    func until() throws -> Int {
        guard let cursor = input["cursor"]?.stringValue, !cursor.isEmpty else { return milliseconds }
        guard let stamp = Int(cursor), String(stamp) == cursor, stamp > 0, stamp <= milliseconds
        else { throw ComponentAdapterError.invalid }
        return stamp
    }

    func pagination(_ body: CJ, count: Int, until: Int) throws -> [String: CJ] {
        guard let token = body["pagination"]?["next"], token != .null else { return [:] }
        guard let n = token.intValue ?? token.stringValue.flatMap(Int.init), n > 0, n < until, count > 0
        else { throw ComponentAdapterError.invalid }
        return ["next": .string(String(n))]
    }

    func domains(_ project: String) async throws -> CJ {
        if let selection {
            guard let domain = selection.domain, input["cursor"] == nil else { throw ComponentAdapterError.denied }
            let item = try await get(["v9","projects",id,"domains",domain])
            guard item["projectId"] == .string(id), item["name"] == .string(domain),
                  case .bool(let verified) = item["verified"] else { throw ComponentAdapterError.denied }
            return result([.object(["title":.string(domain), "detail":.string(verified ? "Verified" : "Unverified"),
                                    "id":.string(domain), "name":.string(domain), "verified":.bool(verified)])],
                          project:project)
        }
        #if DEBUG
        let end = try until()
        let body = try await get(["v9", "projects", id, "domains"], query: [
            .init(name: "limit", value: "20"), .init(name: "order", value: "DESC"),
            .init(name: "until", value: String(end))
        ])
        guard let entries = body["domains"]?.arrayValue, entries.count <= 20 else { throw ComponentAdapterError.invalid }
        var names = Set<String>()
        let rows: [CJ] = try entries.map { item in
            guard item["projectId"] == .string(id), let name = item["name"]?.stringValue, name.utf8.count <= 253,
                  name.wholeMatch(of: /(?:\*\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)+/) != nil, names.insert(name).inserted,
                  case .bool(let verified) = item["verified"] else { throw ComponentAdapterError.denied }
            return .object(["title": .string(name), "detail": .string(verified ? "Verified" : "Unverified"),
                            "id": .string(name), "name": .string(name), "verified": .bool(verified)])
        }
        return result(rows, project: project, fields: try pagination(body, count: entries.count, until: end))
        #else
        throw ComponentAdapterError.denied
        #endif
    }
}
