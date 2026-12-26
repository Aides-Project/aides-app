import AidesCore
import Foundation

enum GroupS10a: ServiceAdapter {
    static let routes = PolarSelection.routes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        try session.route.requirePurposes(request.purposeGrant)
        let account = try session.principal()
        guard request.profile == "polar", session.route.profile == "polar",
              request.operation["id"] == .string(session.route.operation),
              request.localModel == nil, account.entry == "polar", account.declaration == "polar",
              account.method == "oauth", account.origin == PolarSelection.origin, !account.expired,
              !account.privateNetwork, account.endpoint == nil,
              try session.endpoint().url().absoluteString == PolarSelection.root
        else { throw ComponentAdapterError.denied }
        let selection = try PolarSelection(operation: session.route.operation, input: request.input,
            caller: request.caller, selector: request.selector, settings: request.settings,
            subject: account.subject, scopes: account.scopes, grant: request.purposeGrant)
        let api = PolarAPI(selection: selection, budget: .shared, check: {
            try session.route.requirePurposes(request.purposeGrant)
            try await session.check()
        }, get: { path, query, limit in
            try await session.send(.get, path: path, query: query, headers: ["Accept":"application/json"], limit: limit)
        })
        return try await api.read()
    }
}
