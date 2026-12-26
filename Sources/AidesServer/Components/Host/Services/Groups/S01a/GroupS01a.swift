import AidesCore
import Foundation

enum GroupS01a: ServiceAdapter {
    static let routes: [ServiceRoute] = [false, true].flatMap { agent in
        ["search", "article"].map { operation in
            ServiceRoute(profile: "wikipedia", operation: operation + (agent ? "agent" : ""),
                action: "read", origin: "https://en.wikipedia.org", endpoint: .publicAPI("https://en.wikipedia.org"),
                methods: [], scopes: [], callers: agent ? ["agent"] : ["view"],
                inputs: operation == "search" ? ["language", "query", "cursor"] : ["language", "pageid"],
                requiresResource: false, uses: agent ? [.display, .localModel, .cloudModel] : [.display])
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try session.requireSelectedPurposes()
        let request = session.request
        guard let grant = request.purposeGrant, request.binding.entry == "wikipedia",
              request.profile == "wikipedia", session.route.profile == "wikipedia",
              request.action == "read", request.capability == "service",
              request.operation["id"] == .string(session.route.operation),
              request.operation["connection"] == nil, request.selector == nil,
              Set(request.operation["effects"]?.strings ?? []) == ["read", "outbound"]
        else { throw ComponentAdapterError.denied }
        let authority = [request.binding.id.uuidString, request.caller] + grant.sources.sorted() +
            grant.allowed.map(\.rawValue).sorted()
        let query = try WikipediaQuery(operation: session.route.operation, input: request.input, authority: authority)
        let result = try await query.run { language, items in
            try await session.send(.get, path: ["w", "api.php"], query: items, wikipediaLanguage: language)
        }
        try session.requireSelectedPurposes()
        try await session.check()
        return result
    }
}
