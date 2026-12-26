import AidesCore
import Foundation

enum GroupS15a: ServiceAdapter {
    static let routes = GA4Scope.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let route = session.route, request = session.request
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard account.method == "oauth", !account.expired, account.origin == GA4Scope.origin,
              account.entry == route.profile, account.declaration == route.profile,
              route.action == "read", request.profile == route.profile,
              request.operation["id"] == .string(route.operation), request.conditional == nil
        else { throw ComponentAdapterError.denied }
        let scope = try GA4Scope(operation: route.operation, profile: route.profile,
            caller: request.caller, local: request.localModel, input: request.input,
            selector: request.selector, settings: request.settings, subject: account.subject, scopes: account.scopes)
        let api = GA4API(scope: scope, now: .now) { read in
            try route.requirePurposes(request.purposeGrant)
            try await session.check()
            switch read {
            case .accounts(let query):
                return try await session.analyticsAccounts(query: query)
            case .streams(let id, let query):
                guard scope.caller == "view" else { throw ComponentAdapterError.denied }
                return try await session.analyticsStreams(propertyID: id, query: query)
            case .report(let id, let body):
                return try await session.send(.query(body), path: ["v1beta", "properties", id + ":runReport"])
            }
        }
        let result = try await api.execute()
        try await session.check()
        try route.requirePurposes(request.purposeGrant)
        try GA4Days.verifyWindow(scope, result: result, finished: .now)
        return result
    }
}
