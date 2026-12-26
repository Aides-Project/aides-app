import AidesCore
import Foundation

enum GroupS15b: ServiceAdapter {
    static let routes = SearchConsoleScope.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let route = session.route, request = session.request
        try route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard account.method == "oauth", !account.expired, account.origin == ReportRead.console,
              account.entry == route.profile, account.declaration == route.profile,
              route.action == "read", request.profile == route.profile,
              request.operation["id"] == .string(route.operation), request.conditional == nil
        else { throw ComponentAdapterError.denied }
        let scope = try SearchConsoleScope(operation: route.operation, profile: route.profile,
            caller: request.caller, local: request.localModel, input: request.input,
            selector: request.selector, settings: request.settings, subject: account.subject, scopes: account.scopes)
        let api = SearchConsoleAPI(scope: scope, now: .now) { read in
            try route.requirePurposes(request.purposeGrant)
            try await session.check()
            switch read {
            case .sites:
                return try await session.send(.get, path: ["webmasters", "v3", "sites"])
            case .query(let site, let body):
                return try await session.searchAnalytics(site: site, body: body)
            }
        }
        let result = try await api.execute()
        try await session.check()
        try route.requirePurposes(request.purposeGrant)
        return result
    }
}

extension SearchConsoleAPI {
    func execute() async throws -> CJ {
        var response: [String:CJ]
        do {
            if let site = scope.site {
                let window = try SearchConsoleWindow(scope, now: now)
                _ = try await directory()
                response = try await report(site, window)
                if scope.operation == "details" {
                    let detail = try await details(site, window)
                    response.merge(detail) { _, value in value }
                    if response["status"] == .string("empty"), detail["items"]?.list.isEmpty == false {
                        response["status"] = .string("partial")
                        response["partial"] = .bool(true)
                    }
                }
            } else {
                response = try await directory()
            }
        } catch let throttle as Throttled {
            response = ["status": .string("rateLimited"), "retryAfter": .int(throttle.seconds)]
        } catch let failure as ServiceTransportError where [.timeout, .connection].contains(failure) {
            response = ["status": .string("offline")]
        } catch ComponentAdapterError.unavailable {
            response = ["status": .string("unavailable")]
        }
        response["source"] = .string("searchconsole")
        response["fetched"] = .string(now.ISO8601Format())
        if response["items"] == nil { response["items"] = .array([]) }
        let result = CJ.object(response)
        guard try JSONEncoder().encode(result).count <= 32_000 else { throw ComponentAdapterError.limit }
        return result
    }
}
