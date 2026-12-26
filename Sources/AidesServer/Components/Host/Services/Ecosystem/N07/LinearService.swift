import AidesCore
import Foundation

enum EcoN07: MCPAuthorizationSource {
    static var reviewedMCP: [MCPAuthorization] {
        guard let review = LinearMCP.reviewed,
              review.oauth.id == "linearagent", review.oauth.scopes == ["read":"read"],
              review.oauth.resource == "https://mcp.linear.app/mcp/readonly",
              review.pin.wholeMatch(of: /[a-f0-9]{64}/) != nil else { return [] }
        return [review.oauth]
    }

    static func route(_ op: String, _ fields: Set<String>, action: String = "read",
                      scope: String? = nil) -> ServiceRoute {
        var scopes: Set<String> = ["read"]
        if let scope { scopes.insert(scope) }
        return ServiceRoute(profile:"linear", operation:op, action:action, origin:origin,
            endpoint:.official(origin), methods:["oauth"], scopes:scopes,
            callers:op == "blockers" ? ["view","widget","agent"] : ["view","agent"],
            inputs:fields.union(["resource"]), uses:[.display,.localModel])
    }

    static let observed: Set<String> = ["id","key","version","stateId","assigneeId","priority"]
    static let routes: [ServiceRoute] = [
        route("directory", ["kind","cursor"]),
        route("issues", ["cursor","project","cycle","state","assignee","label","mode","title","from","through"]),
        route("blockers", ["cursor"]),
        route("detail", ["id","cursor"]),
        route("create", ["newId","title","stateId"], action:"create", scope:"issues"),
        route("update", observed.union(["field","value"]), action:"update", scope:"issues"),
        route("comment", observed.union(["newId","body"]), action:"create", scope:"comments"),
        ServiceRoute(profile:"linearagent", operation:"search", action:"read", origin:"https://mcp.linear.app",
                     endpoint:.official("https://mcp.linear.app"), methods:["oauth"], scopes:["read"],
                     callers:["agent"], inputs:["resource","title"], uses:[.display,.localModel])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let principal = try session.principal()
        let route = session.route
        guard principal.entry == route.profile, principal.declaration == route.profile,
              principal.origin == route.origin, !principal.expired,
              session.request.binding.entry == route.profile,
              session.request.caller != "agent" || session.request.localModel == true,
              principal.method == "oauth", principal.scopes.isSuperset(of:route.scopes),
              let selector = session.request.selector else { throw ComponentAdapterError.denied }
        if route.profile == "linearagent" { return try await LinearMCP.search(session, team:selector) }
        let input = session.request.input
        let scope = try LinearScope(subject:principal.subject, selector:selector, input:input, writing:route.action != "read")
        let api = LinearAPI(scope:scope, input:input) { command in
            try await LinearGate.shared.check(principal.generation)
            let response = try await session.send(command, path:["graphql"], limit:524_288)
            do { return try data(response) }
            catch ComponentAdapterError.limit {
                await LinearGate.shared.pause(principal.generation, seconds:response.retryAfter ?? 60)
                throw ComponentAdapterError.limit
            }
        }
        switch route.operation {
        case "directory": return try await api.directory(api.text("kind"))
        case "issues","blockers": return try await api.issues(blockers:route.operation == "blockers")
        case "detail": return try await api.detail()
        case "create","update","comment": return try await LinearGate.shared.write(api,route.operation)
        default: throw ComponentAdapterError.denied
        }
    }
}

private actor LinearGate {
    static let shared = LinearGate()
    private var until = [UUID:ContinuousClock.Instant]()
    private var writing = Set<String>()

    func check(_ generation: UUID) throws {
        if let end = until[generation], end > .now { throw ComponentAdapterError.limit }
        until[generation] = nil
    }

    func pause(_ generation: UUID, seconds: Int) {
        until = until.filter { $0.value > .now }
        let end = ContinuousClock.now + .seconds(max(1,min(86400,seconds)))
        until[generation] = max(until[generation] ?? end, end)
    }

    func write(_ api: LinearAPI, _ operation: String) async throws -> CJ {
        let key = api.scope.resource
        guard writing.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(key) }
        return try await api.write(operation)
    }
}
