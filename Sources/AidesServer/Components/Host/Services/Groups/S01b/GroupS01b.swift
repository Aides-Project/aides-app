import AidesCore
import Foundation

enum GroupS01b: ServiceAdapter {
    static let routes: [ServiceRoute] = ["searchentities", "getentity"].flatMap { name in
        [false, true].map { agent in
            ServiceRoute(profile: "wikidata", operation: agent ? name + "agent" : name, action: "read",
                         origin: "https://www.wikidata.org", endpoint: .publicAPI("https://www.wikidata.org"),
                         methods: [], scopes: [], callers: agent ? ["agent"] : ["view"],
                         inputs: name == "getentity" ? ["qid","language"] : ["query","language","cursor"],
                         requiresResource: false, uses: agent ? [.display,.localModel,.cloudModel] : [.display])
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try session.requireSelectedPurposes()
        let request = session.request
        guard request.binding.entry == "wikidata", request.profile == "wikidata",
              request.action == "read", request.operation["id"] == .string(session.route.operation),
              request.operation["connection"] == nil, request.settings["connection"] == nil,
              request.selector == nil, let grant = request.purposeGrant else { throw ComponentAdapterError.denied }
        let query = try WikidataQuery(operation: session.route.operation, input: request.input,
                                      sources: grant.sources.sorted())
        let result = try await query.read { path, parameters in
            try await session.send(.get, path: path, query: parameters, limit: WikidataQuery.limit)
        }
        try await session.check()
        try session.requireSelectedPurposes()
        return result
    }
}
