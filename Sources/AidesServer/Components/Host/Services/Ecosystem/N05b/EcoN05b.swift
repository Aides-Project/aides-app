import AidesCore
import Foundation

/// Raindrop REST personal tokens are for the owner's own use only. Never
/// accept an MCP grant, a package-defined endpoint or a client secret here.
enum EcoN05b: ServiceAdapter {
    static let origin = "https://api.raindrop.io"

    private static func route(_ operation: String, _ action: String, _ fields: Set<String>) -> ServiceRoute {
        var scopes: Set<String> = ["bookmarks.read"]
        if operation == "highlights" { scopes.insert("highlights.read") }
        if action != "read" { scopes.insert("bookmarks.write") }
        return ServiceRoute(profile:"raindrop",operation:operation,action:action,origin:origin,
                            endpoint:.official(origin + "/rest/v1"),methods:["token"],scopes:scopes,
                            callers:["view"],inputs:fields.union(["resource"]),uses:[.display])
    }

    static let routes = [
        route("browse","read",["search","page"]),
        route("highlights","read",["id","version","page"]),
        route("save","create",["link","title","tags"]),
        route("move","update",["id","version","destination"]),
        route("retag","update",["id","version","tags"])
    ]

    static func selected(_ route: ServiceRoute, input: CJ, selector: String?, settings: CJ) throws -> Int {
        guard let selector, let fields = input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }),
              input["resource"] == .string(selector), route.inputs.isSuperset(of: fields.keys)
        else { throw ComponentAdapterError.denied }
        let id = try RaindropValues.identifier(selector)
        var roots = [selector]
        if route.operation == "move" {
            guard let target = input["destination"]?.stringValue, try RaindropValues.identifier(target) != id
            else { throw ComponentAdapterError.denied }
            roots.append(target)
        }
        guard roots.allSatisfy({ settings["resources"]?.strings.contains($0) == true }),
              try DataPurposeConsent(settings).ceiling(for:roots).contains(.display)
        else { throw ComponentAdapterError.denied }
        return id
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal()
        let request = session.request, route = session.route
        guard account.declaration == "raindrop", account.entry == "raindrop", account.origin == origin,
              account.method == "token", account.endpoint == nil, !account.privateNetwork,
              request.binding.entry == "raindrop", request.caller == "view", route.scopes.isSubset(of:account.scopes)
        else { throw ComponentAdapterError.denied }
        let collection = try selected(route,input:request.input,selector:request.selector,settings:request.settings)
        let api = RaindropClient(generation:account.generation) { command,path,query in
            try await RaindropGate.shared.check(account.generation)
            let reply = try await session.send(command,path:path,query:query,limit:1 << 20)
            if [400,401,402,403,404,422,429].contains(reply.status) {
                switch command {
                case .post, .replace: session.rejectSpecializedMutation()
                default: break
                }
            }
            if reply.status == 429 || reply.status == 503 {
                await RaindropGate.shared.pause(account.generation, seconds:reply.retryAfter ?? 60)
            }
            return reply
        }
        switch route.operation {
        case "browse": return try await api.browse(request.input,collection:collection)
        case "highlights": return try await api.highlights(request.input,collection:collection)
        case "save","move","retag":
            return try await RaindropGate.shared.write(api,operation:route.operation,input:request.input,collection:collection)
        default: throw ComponentAdapterError.denied
        }
    }
}

private actor RaindropGate {
    static let shared = RaindropGate()
    private var suspended = [UUID:ContinuousClock.Instant]()
    private var busy = Set<UUID>()

    func check(_ generation: UUID) throws {
        if let until = suspended[generation], until > .now { throw ComponentAdapterError.unavailable }
    }

    func pause(_ generation: UUID, seconds: Int) {
        suspended = suspended.filter { $0.value > .now }
        let until = ContinuousClock.now + .seconds(min(86400,max(1,seconds)))
        suspended[generation] = max(until,suspended[generation] ?? until)
    }

    func write(_ api: RaindropClient, operation: String, input: CJ, collection: Int) async throws -> CJ {
        guard busy.insert(api.generation).inserted else { throw ComponentAdapterError.conflict }
        defer { busy.remove(api.generation) }
        return try await api.change(operation,input:input,collection:collection)
    }
}
