import AidesCore
import Foundation

struct TrelloDelay: Error, Equatable {
    let seconds: Int
}

/// Applies one cooldown per account generation, across all area bindings.
/// Do not queue a second move against the first move's stale preview.
actor TrelloGate {
    static let shared = TrelloGate()
    private var busy = Set<String>()
    private var deadlines = [UUID:ContinuousClock.Instant]()

    func commit(_ api: TrelloAPI) async throws -> CJ {
        let key = api.scope.resource
        guard busy.insert(key).inserted else { throw ComponentAdapterError.conflict }
        defer { busy.remove(key) }
        return try await api.write()
    }

    func check(_ generation: UUID, now: ContinuousClock.Instant = .now) throws {
        try Task.checkCancellation()
        guard let until = deadlines[generation] else { return }
        guard until > now else { deadlines[generation] = nil; return }
        let left = (until - now).components
        throw TrelloDelay(seconds:Int(left.seconds) + (left.attoseconds > 0 ? 1 : 0))
    }

    func delay(_ generation: UUID, seconds: Int, now: ContinuousClock.Instant = .now) {
        deadlines = deadlines.filter { $0.value > now }
        deadlines[generation] = max(deadlines[generation] ?? now,now + .seconds(min(86400,max(1,seconds))))
    }
}

enum GroupS03b: ServiceAdapter {
    static let routes = TrelloScope.routes

    static func decode(_ response: ServiceResponse) throws -> CJ {
        if [429,503].contains(response.status) {
            throw TrelloDelay(seconds:min(86400,max(1,response.retryAfter ?? 60)))
        }
        try response.requireSuccess()
        // The shared duplicate-key validator requires a root object. Card
        // comments and checklists are top-level arrays on the Trello wire.
        let bytes = Data(#"{"value":"#.utf8) + response.body + Data("}".utf8)
        guard [200,201].contains(response.status), OAuthStandardService.isJSON(response),
              let envelope = try? ComponentJSONDocument.decode(bytes,path:"trello",maxDepth:20),
              envelope.objectValue?.count == 1, let json = envelope["value"],
              json.objectValue != nil || json.arrayValue != nil,
              json["error"] == nil, json["errors"] == nil else { throw ComponentAdapterError.invalid }
        return json
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard account.method == "token", account.origin == TrelloScope.origin, account.entry == "trello",
              account.declaration == "trello", account.endpoint == nil, !account.privateNetwork, !account.expired,
              account.installation.uuidString == request.binding.component, request.binding.entry == "trello",
              request.profile == "trello", route.profile == "trello", request.conditional == nil,
              request.operation["connection"] == .string("trello"),
              try session.endpoint().url().absoluteString == TrelloScope.origin
        else { throw ComponentAdapterError.denied }
        let binding = try TaskBasis.fingerprint([account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.generation.uuidString,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version)])
        let scope = try TrelloScope(route.operation,input:request.input,selector:request.selector,
            settings:request.settings,caller:request.caller,scopes:account.scopes,subject:account.subject,binding:binding)
        let gate = TrelloGate.shared
        let api = TrelloAPI(scope:scope,now:.now) { command,path,query in
            try await gate.check(account.generation)
            let response = try await session.send(command,path:path,query:query)
            if [400,401,403,404,422,429].contains(response.status) {
                switch command {
                case .post,.replace: session.rejectSpecializedMutation()
                default: break
                }
            }
            do { return try decode(response) }
            catch let retry as TrelloDelay {
                await gate.delay(account.generation,seconds:retry.seconds)
                throw retry
            }
        }
        return try await run(api,gate:gate)
    }

    static func run(_ api: TrelloAPI, gate: TrelloGate) async throws -> CJ {
        do {
            if api.scope.writing { return try await gate.commit(api) }
            return try await api.read()
        } catch let retry as TrelloDelay {
            guard !api.scope.writing else { throw ComponentAdapterError.unavailable }
            return .object(["status":.string("rateLimited"),"resource":.string(api.scope.resource),
                            "items":.array([]),"retryAfter":.int(retry.seconds)])
        } catch let error as ServiceTransportError where !api.scope.writing && [.connection,.timeout].contains(error) {
            return .object(["status":.string("offline"),"resource":.string(api.scope.resource),"items":.array([])])
        }
    }
}
