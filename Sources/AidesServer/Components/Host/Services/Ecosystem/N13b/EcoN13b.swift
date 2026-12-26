import AidesCore
import Foundation

/// TMDB attribution and commercial approval belong to the distributed app.
/// A user credential or package setting cannot establish either. No approval
/// record or approved logo has been supplied for this build.
enum EcoN13b: ServiceAdapter {
    struct Review: Sendable {
        let commercialMetadata: String
        let approvedCredits: String
        let expires: Date

        func permits(_ now: Date) -> Bool {
            expires > now && [commercialMetadata, approvedCredits].allSatisfy {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    private static let review: Review? = nil
    private static let origin = "https://api.themoviedb.org"
    private static let base = origin + "/3"

    // Also suppress manual credential registration and account discovery.
    static var routes: [ServiceRoute] { approvedRoutes(review) }

    static func approvedRoutes(_ review: Review?, at now: Date = .now) -> [ServiceRoute] {
        guard review?.permits(now) == true else { return [] }
        func route(_ operation: String, _ inputs: Set<String>) -> ServiceRoute {
            ServiceRoute(profile: "tmdb", operation: operation, action: "read", origin: origin,
                         endpoint: .official(base), methods: ["token"], scopes: ["metadata.read"],
                         callers: ["view"], inputs: inputs, requiresResource: false, uses: [.display])
        }
        return [route("searchtitles", ["query", "page", "language"]),
                route("titledetails", ["kind", "tmdbId", "language"])]
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        guard let review, review.permits(.now) else { throw ComponentAdapterError.unavailable }
        let account = try session.principal()
        guard session.route.profile == "tmdb", session.route.action == "read",
              request.caller == "view", request.selector == nil,
              account.entry == "tmdb", account.declaration == "tmdb", account.method == "token",
              account.scopes == ["metadata.read"], account.origin == origin, account.endpoint == nil,
              !account.privateNetwork, try session.endpoint().url().absoluteString == base
        else { throw ComponentAdapterError.denied }
        let operation = try TMDBRequest(operation: session.route.operation, input: request.input)
        let result = try await operation.fetch { path, query in
            guard review.permits(.now) else { throw ComponentAdapterError.unavailable }
            return try await session.send(.get, path: path, query: query, limit: 512 << 10)
        }
        guard review.permits(.now) else { throw ComponentAdapterError.unavailable }
        return result
    }
}
