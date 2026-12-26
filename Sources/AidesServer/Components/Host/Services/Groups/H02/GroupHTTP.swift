import Foundation

/// Private wire formats shared by the service adapters, credential injector
/// and final HTTP field check. No raw headers are exposed to components.
enum GroupHTTP {
    static let shopPath = ["admin", "api", "2026-10", "graphql.json"]
    static let shopResource = "/" + shopPath.joined(separator: "/")
    static let discordAgent = "DiscordBot (https://github.com/Aides-Project, 0.8.3)"

    static func shop(_ endpoint: ServiceEndpoint) -> Bool {
        endpoint.scheme == "https" && !endpoint.privateNetwork &&
            endpoint.authority.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,61}[a-z0-9]\.myshopify\.com/) != nil &&
            (try? endpoint.url().path).map { ["", "/"].contains($0) } == true
    }

    static func trello(_ secret: String) throws -> (key: String, token: String, authorization: String) {
        let parts = secret.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9_-]{1,2048}/) != nil })
        else { throw ComponentAdapterError.denied }
        let key = String(parts[0]), token = String(parts[1])
        return (key, token, "OAuth oauth_consumer_key=\"\(key)\", oauth_token=\"\(token)\"")
    }

    static func replacing(profile: String, on endpoint: ServiceEndpoint, path: [String]) throws -> Bool {
        guard endpoint.scheme == "https", !endpoint.privateNetwork else { return false }
        let resource = try endpoint.url(segments: path).path(percentEncoded: true)
        switch (profile, endpoint.authority) {
        case ("asana", "app.asana.com"):
            return resource.wholeMatch(of: #//api/1\.0/tasks/[1-9][0-9]{0,23}/#) != nil
        case ("trello", "api.trello.com"):
            return resource.wholeMatch(of: #//1/cards/[a-f0-9]{24}/#) != nil
        case ("jira", "api.atlassian.com"):
            return resource.wholeMatch(of: #//ex/jira/[a-f0-9-]+/rest/api/3/issue/[A-Za-z0-9_-]+/#) != nil
        case ("confluence", "api.atlassian.com"):
            return resource.wholeMatch(of: #//ex/confluence/[a-f0-9-]+/wiki/api/v2/pages/[1-9][0-9]*/#) != nil
        case ("feishu", "open.feishu.cn"), ("lark", "open.larksuite.com"):
            return resource.wholeMatch(of: #//open-apis/bitable/v1/apps/[A-Za-z0-9_-]+/tables/[A-Za-z0-9_-]+/records/[A-Za-z0-9_-]+/#) != nil
        case ("blogger", "www.googleapis.com"):
            return resource.wholeMatch(of: #//blogger/v3/blogs/[0-9]+/posts/[0-9]+/#) != nil
        default: return false
        }
    }
}

extension GroupHTTP {
    /// Only the RPC path contains a literal colon. Never rewrite opaque
    /// pagination values or the caller's date filter to change a URL.
    static func healthURL(_ command: ServiceCommand, endpoint: ServiceEndpoint, path: [String],
                          query: [URLQueryItem], scopes: Set<String>) throws -> URL {
        guard case .get = command, !endpoint.privateNetwork,
              try endpoint.url().absoluteString == "https://health.googleapis.com" else {
            throw ComponentAdapterError.denied
        }
        let url = try endpoint.url(segments: path, query: query)
        if path == ["v4", "users", "me", "identity"], query.isEmpty { return url }
        guard path.count == 6, path.prefix(4) == ["v4", "users", "me", "dataTypes"],
              Set(query.map(\.name)).count == query.count,
              Set(query.map(\.name)).isSubset(of: ["pageToken", "pageSize", "filter", "dataSourceFamily"]),
              query.contains(.init(name: "pageSize", value: "25")), query.contains(where: { $0.name == "filter" })
        else { throw ComponentAdapterError.denied }
        if path[4] == "weight", path[5] == "dataPoints", scopes == ["weight"],
           !query.contains(where: { $0.name == "dataSourceFamily" }) { return url }
        guard ["sleep", "exercise"].contains(path[4]), path[5] == "dataPoints:reconcile",
              scopes == [path[4] == "sleep" ? "sleep" : "activity"],
              query.contains(.init(name: "dataSourceFamily", value: "users/me/dataSourceFamilies/google-wearables")),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ComponentAdapterError.denied
        }
        parts.percentEncodedPath = "/" + path.joined(separator: "/")
        guard let result = parts.string else { throw ComponentAdapterError.denied }
        return try endpoint.validate(result)
    }
}
