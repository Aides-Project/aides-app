import Foundation

/// Private wire formats shared by the service adapters, credential injector
/// and final HTTP field check. No raw headers are exposed to components.
enum GroupHTTP {
    static let shopPath = ["admin", "api", "2026-10", "graphql.json"]
    static let shopResource = "/" + shopPath.joined(separator: "/")
    static let discordAgent = "DiscordBot (https://github.com/Aides-Project, 0.8.3)"

    static func shop(_ endpoint: ServiceEndpoint) -> Bool {
        // Match the exact OAuth and ReviewedRelay origin before injecting credentials.
        guard !endpoint.privateNetwork, let origin = try? endpoint.url().absoluteString else { return false }
        return origin.wholeMatch(of: #/https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com/#) != nil
    }

    static func trello(_ secret: String) throws -> (key: String, token: String, authorization: String) {
        let parts = secret.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].wholeMatch(of: /[A-Za-z0-9_-]{1,256}/) != nil,
              parts[1].wholeMatch(of: /[A-Za-z0-9_-]{1,2048}/) != nil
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

extension GroupHTTP {
    enum BloggerAction { case create, edit, publish }

    static func bloggerPath(_ path: [String], for action: BloggerAction) -> Bool {
        guard path.count >= 5, path.prefix(3) == ["blogger", "v3", "blogs"],
              path[3].wholeMatch(of: /[1-9][0-9]{0,19}/) != nil, path[4] == "posts" else { return false }
        if action == .create { return path.count == 5 }
        guard path.count >= 6, path[5].wholeMatch(of: /[1-9][0-9]{0,19}/) != nil else { return false }
        if action == .edit { return path.count == 6 }
        return path.count == 7 && path[6] == "publish"
    }

    /// Bind the empty publish RPC to the exact approved post and instant.
    /// The adapter separately verifies the saved text, role, zone and version.
    static func bloggerPublish(operation: String, input: CJ, selector: String?, path: [String],
                               query: [URLQueryItem], now: Date = .now) throws {
        guard bloggerPath(path, for: .publish), selector == path[3], input["resource"] == .string(path[3]),
              input["id"] == .string(path[5]), input["audience"] == .string("public") else {
            throw ComponentAdapterError.denied
        }
        if operation == "publish", input["when"] == nil, query.isEmpty { return }
        let date = ISO8601DateFormatter()
        guard operation == "schedule", let requested = input["when"]?.stringValue,
              requested.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:Z|[+-][0-9]{2}:[0-9]{2})/) != nil,
              let instant = date.date(from: requested), instant > now,
              query == [URLQueryItem(name: "publishDate", value: date.string(from: instant))]
        else { throw ComponentAdapterError.denied }
    }
}

extension GroupHTTP {
    static let stripeVersion = "2026-12-16.endive"

    static func stripeRead(_ path: String) -> Bool {
        ["/v1/account", "/v1/payment_intents", "/v1/invoices", "/v1/invoice_payments", "/v1/subscriptions",
         "/v1/charges"].contains(path) || path.wholeMatch(of: #//v1/invoices/in_[A-Za-z0-9_-]{1,128}/#) != nil
    }

    static func stripeKey(_ secret: String) -> Bool {
        secret.wholeMatch(of: /rk_test_[A-Za-z0-9_-]{1,512}/) != nil
    }
}

extension GroupHTTP {
    /// Connections are global to the authorized account. Accounting reads
    /// must pin the selected organisation on every page, including rechecks.
    static func xeroRead(operation: String, input: CJ, selector: String?, path: [String],
                         query: [URLQueryItem], headers: [String: String]) throws {
        let denied = ComponentAdapterError.denied
        let json = ["accept": "application/json"]
        if path == ["connections"] {
            guard query.isEmpty, headers == json else { throw denied }
            return
        }
        func valid(_ id: String) -> Bool {
            UUID(uuidString: id)?.uuidString.lowercased() == id && id != "00000000-0000-0000-0000-000000000000"
        }
        guard let tenant = selector, valid(tenant), input["resource"] == .string(tenant),
              headers == ["accept": "application/json", "xero-tenant-id": tenant],
              path.prefix(2) == ["api.xro", "2.0"] else { throw denied }
        let tail = path.dropFirst(2)
        let parameters: Set<String>
        switch operation {
        case "invoice":
            guard let id = input["id"]?.stringValue, valid(id), tail == ["Invoices", id] else { throw denied }
            parameters = []
        case "invoices", "payables", "week":
            guard tail == ["Invoices"] else { throw denied }
            parameters = ["where", "Statuses", "order", "summaryOnly", "pageSize", "page"]
        case "profit":
            guard tail == ["Reports", "ProfitAndLoss"] else { throw denied }
            parameters = ["fromDate", "toDate", "standardLayout", "paymentsOnly"]
        default: throw denied
        }
        guard query.count == parameters.count, Set(query.map(\.name)) == parameters else { throw denied }
    }
}
