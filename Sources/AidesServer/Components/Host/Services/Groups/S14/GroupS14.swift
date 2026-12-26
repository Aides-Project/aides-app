import AidesCore
import Foundation

enum GroupS14: ServiceAdapter {
    static let routes = XeroScope.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let route = session.route, request = session.request
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard route.profile == "xero", request.profile == route.profile,
              account.method == "oauth", account.entry == route.profile, account.declaration == route.profile,
              !account.expired, account.origin == XeroScope.origin, route.origin == XeroScope.origin,
              try session.endpoint().url().absoluteString == XeroScope.origin,
              route.action == "read", request.operation["id"] == .string(route.operation),
              request.conditional == nil else { throw ComponentAdapterError.denied }
        let scope = try XeroScope(operation: route.operation, caller: request.caller, input: request.input,
            selector: request.selector, settings: request.settings, subject: account.subject,
            scopes: account.scopes, now: .now)
        let reader = XeroReader(scope: scope) { call in
            try route.requirePurposes(request.purposeGrant)
            try await session.check()
            return try await session.send(.get, path: call.path, query: call.query, headers: call.headers, limit: 1 << 20)
        }
        let result = try await reader.execute()
        try await session.check()
        try route.requirePurposes(request.purposeGrant)
        return result
    }
}

extension XeroReader {
    func execute() async throws -> CJ {
        try await run { connection in
            switch scope.operation {
            case "invoices", "invoice", "week", "payables": try await invoices(connection)
            case "profit": try await profit()
            default: throw ComponentAdapterError.denied
            }
        }
    }
}
