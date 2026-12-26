import AidesCore
import Foundation

enum EcoN06: ServiceAdapter {
    static let routes = TodoistScope.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), request = session.request
        guard account.method == "oauth", account.entry == "todoist", account.declaration == "todoist",
              account.origin == TodoistScope.origin, !account.expired,
              request.caller != "agent" || request.localModel == true
        else { throw ComponentAdapterError.denied }
        let scope = try TodoistScope(operation:session.route.operation,input:request.input,
            caller:request.caller,selector:request.selector,settings:request.settings,
            subject:account.subject,generation:account.generation,scopes:account.scopes)
        let api = TodoistAPI(scope:scope,now:.now) { path, query, body in
            try await TodoistBackoff.shared.check(account.generation)
            let response = try await session.send(body.map(ServiceCommand.post) ?? .get, path:path, query:query,
                                                  limit:1_048_576)
            if body != nil && [400,401,403,404,422,429].contains(response.status) {
                session.rejectSpecializedMutation()
            }
            do {
                let allowEmpty = body != nil && ["close","reopen"].contains(scope.operation)
                return try TodoistBackoff.decode(response,emptyAllowed:allowEmpty)
            } catch let throttle as TodoistThrottle {
                await TodoistBackoff.shared.delay(account.generation,seconds:throttle.seconds)
                throw throttle
            }
        }
        do {
            if session.route.action == "read" { return try await api.read() }
            return try await TodoistMutations.shared.perform(api)
        } catch let limit as TodoistThrottle {
            guard session.route.action == "read" else { throw ComponentAdapterError.unavailable }
            return .object(["status":.string("rateLimited"),"retryAfter":.int(limit.seconds),
                            "resource":.string(scope.project),"items":.array([])])
        } catch let failure as ServiceTransportError where session.route.action == "read" && [.connection,.timeout].contains(failure) {
            return .object(["status":.string("offline"),"resource":.string(scope.project),"items":.array([])])
        }
    }
}
