import AidesCore
import Foundation

enum EcoN08: MCPAuthorizationSource {
    static let origin = "https://api.airtable.com"

    static func route(_ name: String, _ keys: Set<String>, action: String = "read") -> ServiceRoute {
        var scopes: Set<String> = ["schema"]
        if name != "catalog" { scopes.insert("read") }
        if action != "read" { scopes.insert("write") }
        return .init(profile:"airtable", operation:name, action:action, origin:origin,
                     endpoint:.official(origin + "/v0"), methods:["oauth"], scopes:scopes,
                     callers:name == "summary" ? ["widget"] : ["view","agent"],
                     inputs:keys.union(["resource"]), uses:name == "summary" ? [.display] : [.display,.localModel])
    }

    static let routes: [ServiceRoute] = [
        route("catalog", []),
        route("records", ["sort","direction","filter","predicate","term","compare","cursor"]),
        route("summary", []),
        route("detail", ["id"]),
        route("create", ["schema","field","value"], action:"create"),
        route("update", ["schema","field","value","id","version","before","clear"], action:"update"),
        .init(profile:"airtableagent", operation:"search", action:"read", origin:"https://mcp.airtable.com",
              endpoint:.official("https://mcp.airtable.com"), methods:["oauth"], scopes:["schema","read"],
              callers:["agent"], inputs:["resource"], uses:[.display,.localModel])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), route = session.route, request = session.request
        guard account.entry == route.profile, account.declaration == route.profile, account.method == "oauth",
              !account.expired, account.origin == route.origin, account.scopes.isSuperset(of:route.scopes),
              request.binding.entry == route.profile, request.caller != "agent" || request.localModel == true,
              let selector = request.selector else { throw ComponentAdapterError.denied }
        let scope = try AirtableScope(selector, input:request.input, writing:route.action != "read")
        if route.profile == "airtableagent" {
            guard request.caller == "agent", !reviewedMCP.isEmpty else { throw ComponentAdapterError.unavailable }
            return try await mcp(scope, pin:reviewed?.pin) { arguments, pin in
                try await session.remoteMCP(path:["mcp"], tool:"list_records", schemaDigest:pin, arguments:arguments)
            }
        }
        guard AirtableScope.valid(account.subject,"usr") else { throw ComponentAdapterError.denied }
        let api = AirtableAPI(scope:scope, generation:account.generation, input:request.input) { command,path,query in
            try await AirtableGate.shared.admit(scope.base)
            let response = try await session.send(command, path:path, query:query)
            if response.status == 429 {
                await AirtableGate.shared.pause(scope.base, seconds:response.retryAfter ?? 30)
            }
            return try decode(response)
        }
        switch route.operation {
        case "catalog","records","detail","summary": return try await api.read(route.operation)
        case "create","update": return try await AirtableGate.shared.change(api, create:route.operation == "create")
        default: throw ComponentAdapterError.denied
        }
    }

    static func decode(_ response: ServiceResponse) throws -> CJ {
        if response.status == 429 { throw ComponentAdapterError.limit }
        if response.status == 422 { throw ComponentAdapterError.conflict }
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response) else { throw ComponentAdapterError.invalid }
        let root = try ComponentJSONDocument.decode(response.body, path:"airtable", maxDepth:24)
        guard root.objectValue != nil, root["error"] == nil, root["errors"] == nil else {
            throw ComponentAdapterError.failed
        }
        return root
    }
}

/// Airtable's limit is per base even across authorized users. Do not queue a
/// mutation behind a quota pause or retry an uncertain network submission.
private actor AirtableGate {
    static let shared = AirtableGate()
    private var next = [String:ContinuousClock.Instant]()
    private var writing = Set<String>()

    func admit(_ base: String) async throws {
        while let instant = next[base], instant > .now {
            if instant > .now + .seconds(1) { throw ComponentAdapterError.limit }
            try await Task.sleep(until:instant,clock:.continuous)
        }
        try Task.checkCancellation()
        next = next.filter { $0.value > .now }
        next[base] = .now + .milliseconds(220)
    }

    func pause(_ base: String, seconds: Int) {
        next[base] = .now + .seconds(max(30,min(86_400,seconds)))
    }

    func change(_ api: AirtableAPI, create: Bool) async throws -> CJ {
        let base = api.scope.base
        guard writing.insert(base).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(base) }
        return try await api.write(create:create)
    }
}
