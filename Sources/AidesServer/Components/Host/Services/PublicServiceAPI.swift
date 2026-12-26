import AidesCore
import Foundation

extension ServiceRoute {
    /// Anonymous here means credential-free. An adapter, installation,
    /// selected resources, effects, and purpose approval are still required.
    func publicEndpoint(for descriptor: CJ) throws -> ServiceEndpoint {
        guard case .publicAPI(let literal) = endpoint, ["read", "refresh"].contains(action),
              descriptor["connection"] == nil, methods.isEmpty, scopes.isEmpty, optionalScopes.isEmpty
        else { throw ComponentAdapterError.denied }
        let target = try ServiceEndpoint(official: literal.description)
        guard target.scheme == "https", origin == "https://" + target.authority,
              PublicServiceAPI.hosts[target.authority] == profile else { throw ComponentAdapterError.denied }
        return target
    }
}

enum PublicServiceAPI {
    static let hosts = [
        "cdn.mbta.com": "gtfs",
        "api.worldbank.org": "worldbank", "www.sec.gov": "sec", "data.sec.gov": "sec",
        "api.zotero.org": "zotero", "api.openalex.org": "openalex", "api.crossref.org": "crossref",
        "eutils.ncbi.nlm.nih.gov": "pubmed", "openlibrary.org": "openlibrary", "books.googleapis.com": "googlebooks"
    ].merging(PublicCatalog.hosts) { previous, _ in previous }

    static func check(_ plan: ServicePlan, endpoint: ServiceEndpoint, url: URL, limit: Int) throws {
        if PublicCatalog.hosts[endpoint.authority] != nil {
            return try PublicCatalog.check(plan, endpoint: endpoint, url: url, limit: limit)
        }
        let denied = ComponentAdapterError.denied
        let parts = URLComponents(url: try endpoint.validate(url.absoluteString), resolvingAgainstBaseURL: false)
        let blocked = ["api_key", "apikey", "key", "access_token", "token", "_method", "method", "callback"]
        guard plan.method == "GET", !plan.mutating, plan.body == nil, !endpoint.privateNetwork,
              hosts[endpoint.authority] != nil,
              plan.headers.keys.allSatisfy({ ["accept", "user-agent", "if-none-match", "if-modified-since"].contains($0) }),
              !(parts?.queryItems ?? []).contains(where: { blocked.contains($0.name.lowercased()) })
        else { throw denied }
        let path = url.path(percentEncoded: true)
        switch endpoint.authority {
        case "cdn.mbta.com":
            guard parts?.query == nil, ["/realtime/TripUpdates.json", "/realtime/Alerts.json"].contains(path),
                  plan.headers.keys.allSatisfy({ $0 == "accept" }) else { throw denied }
        case "data.sec.gov", "www.sec.gov":
            guard limit <= 16 << 20 else { throw ComponentAdapterError.limit }
            guard parts?.query == nil, let agent = plan.headers["user-agent"],
                  agent.hasPrefix("Aides"), agent.utf8.count <= 256,
                  agent.contains(/[A-Za-z0-9_.+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) else { throw denied }
            if endpoint.authority == "www.sec.gov" {
                guard path == "/files/company_tickers.json" else { throw denied }
            } else {
                guard path.wholeMatch(of: /\/submissions\/CIK[0-9]{10}(?:-submissions-[0-9]{3})?\.json/) != nil ||
                      path.wholeMatch(of: /\/api\/xbrl\/companyconcept\/CIK[0-9]{10}\/[a-z0-9-]{1,32}\/[A-Za-z0-9_]{1,256}\.json/) != nil
                else { throw denied }
            }
        case "api.worldbank.org": guard path.hasPrefix("/v2/") else { throw denied }
        case "books.googleapis.com": guard path.hasPrefix("/books/v1/volumes") else { throw denied }
        case "eutils.ncbi.nlm.nih.gov":
            guard ["/entrez/eutils/esearch.fcgi", "/entrez/eutils/esummary.fcgi"].contains(path) else { throw denied }
        case "api.openalex.org" where path == "/authors": break
        case "api.crossref.org", "api.openalex.org":
            guard path == "/works" || path.hasPrefix("/works/") else { throw denied }
        case "api.zotero.org":
            guard path.hasPrefix("/users/") || path.hasPrefix("/groups/") else { throw denied }
        case "openlibrary.org":
            guard path == "/search.json" || path.hasPrefix("/isbn/") || path == "/api/books" ||
                  path.hasPrefix("/works/") || path.hasPrefix("/books/") else { throw denied }
        default: throw denied
        }
        if !endpoint.authority.hasSuffix(".sec.gov"), limit > 4 << 20 { throw ComponentAdapterError.limit }
    }
}
