import AidesCore
import Foundation

struct AsanaRetry: Error, Equatable {
    let seconds: Int
}

/// Serialise concurrent writes to a task across its project memberships.
/// Never queue a stale approval or retry after an ambiguous response.
actor AsanaGate {
    static let shared = AsanaGate()
    private var writing = Set<String>()
    private var deadlines = [UUID:ContinuousClock.Instant]()

    func write(_ api: AsanaAPI) async throws -> CJ {
        let key = api.scope.workspace + "." +
            (api.scope.operation == "create" ? "project." + api.project : "task." + api.text("id"))
        guard writing.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(key) }
        return try await api.write()
    }

    func check(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        guard let until = deadlines[generation] else { return }
        guard until > now else { deadlines[generation] = nil; return }
        let left = (until - now).components
        throw AsanaRetry(seconds:Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0))
    }

    func delay(_ generation: UUID, seconds: Int, now: ContinuousClock.Instant = .now) {
        deadlines = deadlines.filter { $0.value > now }
        deadlines[generation] = max(deadlines[generation] ?? now,now + .seconds(min(86400,max(1,seconds))))
    }
}

enum GroupS03a: ServiceAdapter {
    static let routes = AsanaScope.routes

    static func decode(_ response: ServiceResponse) throws -> CJ {
        if [429,503].contains(response.status) {
            throw AsanaRetry(seconds:min(86400,max(1,response.retryAfter ?? 60)))
        }
        try response.requireSuccess()
        guard [200,201].contains(response.status), OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body,path:"asana",maxDepth:20,
                                                            unsignedNumberKeys:["num_subtasks"]),
              value["errors"] == nil, value["error"] == nil, let data = value["data"],
              data.objectValue != nil || data.arrayValue != nil else { throw ComponentAdapterError.invalid }
        return value
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard account.method == "oauth", account.origin == AsanaScope.origin,
              account.entry == "asana", account.declaration == "asana", account.endpoint == nil,
              !account.privateNetwork, !account.expired, account.installation.uuidString == request.binding.component,
              request.binding.entry == "asana", request.profile == "asana", route.profile == "asana",
              request.operation["connection"] == .string("asana"), request.conditional == nil,
              try session.endpoint().url().absoluteString == AsanaScope.base
        else { throw ComponentAdapterError.denied }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version)])
        let scope = try AsanaScope(route.operation,input:request.input,selector:request.selector,
            settings:request.settings,caller:request.caller,scopes:account.scopes,
            subject:account.subject,binding:binding)
        // HostRequest pins the primary selection and binding. Check every
        // extra resource against the live installed operation and account too.
        @Sendable func checkAdditional() async throws {
            guard !scope.additional.isEmpty else { return }
            let state = await request.store.snapshot()
            for resource in scope.additional {
                let grant = try DataPurposePolicy.grant(for:request.operation,binding:request.binding,
                                                         state:state,resource:resource)
                try route.requirePurposes(grant)
            }
        }
        let gate = AsanaGate.shared
        let api = AsanaAPI(scope:scope,now:.now) { command,path,query in
            try await checkAdditional()
            try await gate.check(account.generation)
            let response = try await session.send(command,path:path,query:query,limit:1 << 20)
            if [400,401,403,404,422,429].contains(response.status) {
                switch command {
                case .replace,.post: session.rejectSpecializedMutation()
                default: break
                }
            }
            do { return try decode(response) }
            catch let retry as AsanaRetry {
                await gate.delay(account.generation,seconds:retry.seconds)
                throw retry
            }
        }
        do {
            if route.action == "read" {
                let value = try await api.read()
                try await checkAdditional()
                return value
            }
            return try await gate.write(api)
        } catch let retry as AsanaRetry {
            guard route.action == "read" else { throw ComponentAdapterError.unavailable }
            return .object(["status":.string("rateLimited"),"resource":.string(scope.resource),
                            "items":.array([]),"retryAfter":.int(retry.seconds)])
        } catch let error as ServiceTransportError where route.action == "read" && [.connection,.timeout].contains(error) {
            return .object(["status":.string("offline"),"resource":.string(scope.resource),"items":.array([])])
        }
    }
}
