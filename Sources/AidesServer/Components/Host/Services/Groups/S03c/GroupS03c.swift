import AidesCore
import Foundation

struct JiraBackoff: Error, Equatable {
    let seconds: Int
}

actor JiraGate {
    static let shared = JiraGate()
    private var deadlines = [UUID:ContinuousClock.Instant]()
    private var writing = Set<String>()

    /// A re-entrant second approval from another device must not slip between
    /// validation and dispatch. No queue of stale writes after reconciliation.
    func write(_ api: JiraAPI) async throws -> CJ {
        let key = api.scope.cloud + "." + (api.scope.route.operation == "create"
            ? "project." + api.scope.project : "issue." + api.scope.text("id"))
        guard writing.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(key) }
        return try await api.write()
    }

    func check(_ generation: UUID, at now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        guard let deadline = deadlines[generation] else { return }
        if deadline <= now { deadlines[generation] = nil; return }
        let time = (deadline - now).components
        throw JiraBackoff(seconds:Int(time.seconds) + (time.attoseconds > 0 ? 1 : 0))
    }

    func wait(_ generation: UUID, seconds: Int, at now: ContinuousClock.Instant = .now) {
        deadlines = deadlines.filter { $0.value > now }
        deadlines[generation] = max(deadlines[generation] ?? now,now + .seconds(min(86400,max(1,seconds))))
    }
}

enum GroupS03c: ServiceAdapter {
    static let routes = JiraScope.routes

    static func decode(_ reply: ServiceResponse, expected: Int) throws -> CJ {
        if [429,503].contains(reply.status) {
            throw JiraBackoff(seconds:min(86400,max(1,reply.retryAfter ?? 60)))
        }
        try reply.requireSuccess()
        guard reply.status == expected else { throw ComponentAdapterError.invalid }
        if expected == 204 {
            guard reply.body.isEmpty else { throw ComponentAdapterError.invalid }
            return .null
        }
        // The strict document decoder requires an object root. Site discovery
        // and user search both return arrays. Keep duplicate-key checks intact.
        let bytes = Data(#"{"result":"#.utf8) + reply.body + Data("}".utf8)
        guard OAuthStandardService.isJSON(reply),
              let envelope = try? ComponentJSONDocument.decode(bytes,path:"jira",maxDepth:25,
                                                              unsignedNumberKeys:["total","startAt","maxResults"]),
              envelope.objectValue?.count == 1, let data = envelope["result"],
              data.objectValue != nil || data.arrayValue != nil, data["error"] == nil,
              data["errors"] == nil || data["errors"] == .object([:]),
              data["errorMessages"] == nil || data["errorMessages"] == .array([])
        else { throw ComponentAdapterError.invalid }
        return data
    }

    static func run(_ api: JiraAPI) async throws -> CJ {
        if api.scope.route.action != "read" {
            do { return try await JiraGate.shared.write(api) }
            catch is JiraBackoff { throw ComponentAdapterError.unavailable }
        }
        do { return try await api.read() }
        catch let retry as JiraBackoff {
            return .object(["status":.string("rateLimited"),"resource":.string(api.scope.resource),
                            "items":.array([]),"retryAfter":.int(retry.seconds)])
        } catch let error as ServiceTransportError where [.timeout,.connection].contains(error) {
            return .object(["status":.string("offline"),"resource":.string(api.scope.resource),"items":.array([])])
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard account.method == "oauth", account.origin == JiraScope.origin, account.entry == "jira",
              account.declaration == "jira", account.endpoint == nil, !account.privateNetwork, !account.expired,
              account.installation.uuidString == request.binding.component, request.binding.entry == "jira",
              request.profile == "jira", route.profile == "jira", request.operation["connection"] == .string("jira"),
              request.conditional == nil, try session.endpoint().url().absoluteString == JiraScope.origin
        else { throw ComponentAdapterError.denied }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version)])
        let scope = try JiraScope(route.operation,input:request.input,selector:request.selector,
            settings:request.settings,caller:request.caller,scopes:account.scopes,subject:account.subject,binding:binding)
        let gate = JiraGate.shared
        let api = JiraAPI(scope:scope,now:.now) { command,path,query in
            try await gate.check(account.generation)
            let expected: Int
            switch command {
            case .get: expected = 200
            case .post: expected = route.operation == "transition" ? 204 : 201
            case .replace: expected = 204
            default: throw ComponentAdapterError.denied
            }
            let reply = try await session.send(command,path:path,query:query,limit:1 << 20)
            if expected != 200 && [400,401,403,404,422,429].contains(reply.status) {
                session.rejectSpecializedMutation()
            }
            do { return try decode(reply,expected:expected) }
            catch let retry as JiraBackoff {
                await gate.wait(account.generation,seconds:retry.seconds)
                throw retry
            }
        }
        return try await run(api)
    }
}
