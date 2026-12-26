import AidesCore
import Foundation

/// Approved reporting RPCs have no write capability, discovery URLs, caller
/// headers or method overrides. Business adapters construct all nested fields.
enum ReportRead {
    static let analytics = "https://analyticsdata.googleapis.com"
    static let admin = "https://analyticsadmin.googleapis.com"
    static let console = "https://www.googleapis.com"
    static let gaProfiles: Set<String> = ["ga4", "ga4agent"]
    static let searchProfiles: Set<String> = ["searchconsole", "searchconsoleagent"]
    static let profiles = gaProfiles.union(searchProfiles)

    static func prepare(_ command: ServiceCommand, profile: String, endpoint: ServiceEndpoint,
                        path: [String], action: String, headers: [String: String]) throws -> ServicePlan {
        guard action == "read", headers.isEmpty, !endpoint.privateNetwork else { throw ComponentAdapterError.denied }
        if gaProfiles.contains(profile), try endpoint.url().absoluteString == analytics,
           path.count == 3, path.prefix(2) == ["v1beta", "properties"],
           path[2].wholeMatch(of: /[1-9][0-9]{0,18}:runReport/) != nil, case .query(let body) = command {
            return try post(body, analytics: true)
        }
        guard searchProfiles.contains(profile), try endpoint.url().absoluteString == console,
              path == ["webmasters", "v3", "sites"], case .get = command else { throw ComponentAdapterError.denied }
        return ServicePlan(method: "GET", headers: ["accept": "application/json"], body: nil, mutating: false)
    }

    static func post(_ body: CJ, analytics: Bool) throws -> ServicePlan {
        let required: Set<String> = analytics ? ["metrics", "dateRanges"] : ["startDate", "endDate"]
        let optional: Set<String> = analytics
            ? ["dimensions", "offset", "limit", "orderBys", "dimensionFilter", "keepEmptyRows"]
            : ["dimensions", "type", "dimensionFilterGroups", "rowLimit", "startRow", "aggregationType", "dataState"]
        guard let fields = body.objectValue, required.isSubset(of: fields.keys),
              required.union(optional).isSuperset(of: fields.keys) else { throw ComponentAdapterError.denied }
        let data = try JSONEncoder().encode(body)
        guard data.count <= 32 << 10 else { throw ComponentAdapterError.limit }
        return ServicePlan(method: "POST", headers: ["content-type": "application/json", "accept": "application/json"],
                           body: data, mutating: false)
    }

    static func accountURL(_ endpoint: ServiceEndpoint, property: String?, query: [URLQueryItem]) throws -> URL {
        guard try endpoint.url().absoluteString == admin, !endpoint.privateNetwork,
              Set(query.map(\.name)).count == query.count, query.count <= 2 else { throw ComponentAdapterError.denied }
        for item in query {
            guard let value = item.value, !value.isEmpty, value.utf8.count <= 4096,
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  item.name == "pageToken" || (item.name == "pageSize" && ["50", "100"].contains(value))
            else { throw ComponentAdapterError.denied }
        }
        if let property {
            guard property.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil else { throw ComponentAdapterError.denied }
            return try endpoint.url(segments: ["v1beta", "properties", property, "dataStreams"], query: query)
        }
        return try endpoint.url(segments: ["v1beta", "accountSummaries"], query: query)
    }

    static func target(_ site: String) throws -> URL {
        // A site is a verified *identifier* embedded in one Google path
        // segment. It is never used as a destination or an outbound link.
        let domain = site.hasPrefix("sc-domain:")
        let input = domain ? "https://" + String(site.dropFirst(10)) : site
        guard (1...2048).contains(site.utf8.count),
              let parts = URLComponents(string: input, encodingInvalidCharacters: false),
              let host = parts.host, let scheme = parts.scheme, ["https", "http"].contains(scheme),
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil,
              parts.port == nil, !domain || parts.path.isEmpty, !input.contains("%"),
              input == scheme + "://" + host + parts.path,
              host.wholeMatch(of: /[A-Za-z0-9.-]{1,253}/) != nil,
              let key = site.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))),
              let url = URL(string: console + "/webmasters/v3/sites/" + key + "/searchAnalytics/query",
                            encodingInvalidCharacters: false) else { throw ComponentAdapterError.denied }
        _ = try ServiceEndpoint(official: "https://" + host + parts.path)
        return url
    }
}
