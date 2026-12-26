import AidesCore
import Foundation

enum EcoE02b: ServiceAdapter {
    static let base = "https://graph.microsoft.com/v1.0"
    static let routes: [ServiceRoute] = {
        let edit: Set<String> = ["title","importance","status","startUTC","deadlineUTC","reminderUTC"]
        let observed: Set<String> = ["id","version","previous"]
        func route(_ operation: String, _ keys: Set<String>, _ action: String = "read") -> ServiceRoute {
            let bound = operation != "lists"
            return .init(profile:"mstodo",operation:operation,action:action,origin:"https://graph.microsoft.com",
                endpoint:.official(base),methods:["oauth"],scopes:action == "read" ? ["read"] : ["read","write"],
                callers:["view"],inputs:bound ? keys.union(["resource"]) : keys,requiresResource:bound,uses:[.display])
        }
        return [
            route("lists",["offset"]),route("tasks",["filter","offset"]),route("checklist",observed),
            route("create",edit.union(["listVersion"]),"create"),route("edit",observed.union(edit),"update"),
            route("complete",observed,"update"),route("reopen",observed,"update"),route("delete",observed,"delete")
        ]
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let user = try session.principal(), request = session.request
        guard user.entry == "mstodo", user.declaration == "mstodo", user.method == "oauth", !user.expired,
              user.origin == "https://graph.microsoft.com", try session.endpoint().url().absoluteString == base,
              request.binding.component == user.installation.uuidString, request.binding.entry == "mstodo"
        else { throw ComponentAdapterError.denied }
        let scope = try GraphTaskScope(operation:session.route.operation,caller:request.caller,
            selector:request.selector,settings:request.settings,input:request.input,scopes:user.scopes,
            subject:user.subject,generation:user.generation,account:user.name)
        let api = GraphTaskAPI(scope:scope,now:.now) { command,path,query,link in
            try await GraphTaskGate.shared.check(user.generation)
            let response: ServiceResponse
            if let link {
                let url = try session.endpoint().url(segments:path,query:query)
                var pages = ServicePagination(initial:url)
                response = try await session.next(link,pages:&pages) { GraphTaskAPI.valid($0,for:query) }
            } else {
                response = try await session.send(command,path:path,query:query,limit:1 << 20)
            }
            if case .get = command {} else if [400,401,403,404,422,429].contains(response.status) {
                session.rejectSpecializedMutation()
            }
            if [429,503].contains(response.status) {
                await GraphTaskGate.shared.delay(user.generation,seconds:response.retryAfter ?? 30)
            }
            return response
        }
        if session.route.action == "read" { return try await api.read() }
        return try await GraphTaskGate.shared.mutate(api)
    }
}

private actor GraphTaskGate {
    static let shared = GraphTaskGate()
    private var writing = Set<String>()
    private var throttled = [UUID:Date]()

    func check(_ key: UUID) throws {
        if let date = throttled[key], date > .now { throw ComponentAdapterError.unavailable }
        throttled[key] = nil
    }

    func delay(_ key: UUID, seconds: Int) {
        throttled = throttled.filter { $0.value > .now }
        let due = Date.now.addingTimeInterval(TimeInterval(max(1,seconds)))
        throttled[key] = max(throttled[key] ?? .distantPast,due)
    }

    // Graph To Do does not document an atomic conditional PATCH. Serialize
    // local writes across connections, then re-read immediately before use.
    func mutate(_ api: GraphTaskAPI) async throws -> CJ {
        let key = api.scope.subject + "/" + api.scope.resource
        guard writing.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(key) }
        return try await api.write()
    }
}

struct GraphTaskScope: Sendable {
    let operation: String
    let input: CJ
    let resource: String
    let account: String
    let subject: String
    let generation: UUID
    let canWrite: Bool
    let offset: Int

    init(operation: String, caller: String, selector: String?, settings: CJ, input: CJ,
         scopes: Set<String>, subject: String, generation: UUID, account: String) throws {
        guard let route = EcoE02b.routes.first(where:{ $0.operation == operation }),
              route.callers.contains(caller), route.scopes.isSubset(of:scopes), scopes.isSubset(of:["read","write"]),
              let fields = input.objectValue, route.inputs.isSuperset(of:fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }),
              subject.wholeMatch(of:/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}:[A-Za-z0-9-]{1,128}/) != nil
        else { throw ComponentAdapterError.denied }
        if route.requiresResource {
            guard let selector, settings["resources"] == .array([.string(selector)]),
                  input["resource"] == .string(selector) else { throw ComponentAdapterError.denied }
            resource = try GraphTask.identifier(selector)
        } else {
            guard selector == nil else { throw ComponentAdapterError.denied }
            resource = ""
        }
        let value = input["offset"]?.stringValue ?? "0"
        guard let position = Int(value), String(position) == value, (0..<1600).contains(position)
        else { throw ComponentAdapterError.invalid }
        if operation == "tasks" {
            guard ["all","undated","scheduled","overdue"].contains(try input.field("filter")) else {
                throw ComponentAdapterError.invalid
            }
        }
        offset = position
        self.subject = subject
        self.input = input
        self.operation = operation
        self.account = account
        self.generation = generation
        canWrite = scopes.contains("write")
    }

    func version(_ list: CJ) throws -> String {
        guard list["id"] == .string(resource) else { throw ComponentAdapterError.denied }
        return try TaskBasis.fingerprint([.string(subject),.string(generation.uuidString),list] as [CJ])
    }
}
