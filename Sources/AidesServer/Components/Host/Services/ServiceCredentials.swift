import AidesCore
import Foundation

extension ServiceEndpoint {
    /// A tenant is the whole selected HTTPS base, including the port and
    /// every prefix segment. Never infer a private-network grant from DNS.
    static func selfHosted(_ account: HostAccount) throws -> ServiceEndpoint {
        guard let source = ComponentServiceSource.source(account.declaration), source.bound,
              source.id == account.entry, account.origin == source.origin, source.method == account.method,
              let address = account.endpoint, !ComponentServiceSource.reserves(address) else {
            throw ComponentAdapterError.denied
        }
        let target = try ServiceEndpoint(bound: address, privateNetwork: account.privateNetwork)
        let path = try target.url().path(percentEncoded: true)
        guard target.scheme == "https", !target.host.hasSuffix(".invalid"),
              path.split(separator: "/").allSatisfy({ $0.wholeMatch(of: /[a-zA-Z0-9._~-]{1,128}/) != nil }),
              !["api", "wp-json"].contains(path.split(separator: "/").last?.lowercased() ?? "")
        else { throw ComponentAdapterError.denied }
        return target
    }
}

enum ServiceCredentials {
    /// The caller supplies a verified account and a request built by a native
    /// route. Scope is checked separately when the host reads the secret.
    static func apply(_ secret: String, account: HostAccount, endpoint: ServiceEndpoint,
                      url: inout URL, headers: inout [String: String], method: String = "GET") throws {
        let denied = ComponentAdapterError.denied
        _ = try endpoint.validate(url.absoluteString)
        guard !secret.isEmpty, !account.expired, endpoint.scheme == "https",
              headers.keys.allSatisfy({
                  !["authorization", "x-api-key", "x-apikey", "zotero-api-key", "x-shopify-access-token"].contains($0.lowercased())
              }) else { throw denied }
        func basic(_ user: String, _ password: String) throws -> String {
            guard !user.isEmpty, !user.contains(":") else { throw denied }
            return "Basic " + Data((user + ":" + password).utf8).base64EncodedString()
        }
        guard let source = ComponentServiceSource.source(account.declaration) else {
            // Existing dedicated adapters retain their own origin and account checks.
            switch account.method {
            case "appPassword": headers["Authorization"] = try basic(account.subject, secret)
            case "token", "oauth": headers["Authorization"] = "Bearer " + secret
            default: throw denied
            }
            return
        }
        guard source.id == account.entry, account.method == source.method, account.origin == source.origin,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw denied }
        var path = parts.percentEncodedPath
        if source.bound {
            let bound = try ServiceEndpoint.selfHosted(account)
            guard try bound.url() == endpoint.url(), bound.privateNetwork == endpoint.privateNetwork else { throw denied }
            let root = try bound.url().path(percentEncoded: true)
            path = "/" + path.dropFirst(root.count).drop(while: { $0 == "/" })
        } else {
            guard account.endpoint == nil, !account.privateNetwork, !endpoint.privateNetwork,
                  "https://" + endpoint.authority == source.origin else { throw denied }
        }
        let reserved = ["api_key", "apikey", "key", "access_token", "token", "_method", "method",
                        "callback", "rest_route", "_jsonp"]
        guard !(parts.queryItems ?? []).contains(where: { reserved.contains($0.name.lowercased()) }) else { throw denied }
        let roots: [String]
        switch source.id {
        case "nextcloud", "caldav", "carddav":
            guard parts.query == nil else { throw denied }
            let scope = try DAVScope(profile: source.id, uid: account.subject)
            try checkDAV(scope, endpoint: endpoint, target: url, method: method)
            if let destination = headers["destination"] {
                guard source.id == "nextcloud", ["MOVE", "COPY"].contains(method) else { throw denied }
                try checkDAV(scope, endpoint: endpoint, target: endpoint.validate(destination), method: method)
            }
            headers["Authorization"] = try NextcloudCredential.decode(secret, subject: account.subject).authorization
            return
        case "trello":
            guard ["GET", "POST", "PUT"].contains(method) else { throw denied }
            roots = ["/1/members", "/1/boards", "/1/cards", "/1/lists", "/1/actions"]
        case "stripe":
            guard method == "GET", secret.wholeMatch(of: /rk_test_[a-zA-Z0-9_]+/) != nil else { throw denied }
            roots = ["/v1/account", "/v1/payment_intents", "/v1/invoices", "/v1/invoice_payments",
                     "/v1/subscriptions", "/v1/charges", "/v1/refunds"]
        case "sentry":
            guard method == "GET" else { throw denied }
            roots = ["/api/0/"]
        case "mastodon": roots = ["/api/v1/", "/api/v2/"]
        case "shopify":
            guard method == "POST", GroupHTTP.shop(endpoint), path == GroupHTTP.shopResource,
                  parts.query == nil, account.subject.hasPrefix(endpoint.host + ":") else { throw denied }
            headers["X-Shopify-Access-Token"] = secret
            return
        case "paperless": roots = ["/api/"]
        case "immich":
            if method == "DELETE" {
                let segments = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard parts.query == nil, ImmichWrite.membership(segments) else { throw denied }
            }
            roots = ["/api/"]
        case "wordpress": roots = ["/wp-json/wp/v2/"]
        case "homehistory":
            guard method == "GET" else { throw denied }
            let sensor = path.wholeMatch(of: /\/api\/states\/sensor\.[a-z0-9_]+/) != nil
            roots = sensor ? [path] : ["/api/history/period/"]
        case "readwise": roots = ["/api/v2/"]
        case "raindrop": roots = ["/rest/v1/"]
        case "reader": roots = ["/api/v3/", "/api/v2/auth/"]
        case "zotero": roots = ["/users/", "/groups/", "/keys/current"]
        case "toggl": roots = ["/api/v9/"]
        case "usda": roots = ["/fdc/v1/"]
        case "aeroapi": roots = ["/aeroapi/flights/"]
        case "openalex": roots = ["/works"]
        case "pubmed": roots = ["/entrez/eutils/esearch.fcgi", "/entrez/eutils/esummary.fcgi"]
        case "tmdb": roots = ["/3/"]
        case "googlebooks": roots = ["/books/v1/volumes"]
        case "youtubepublic":
            guard account.scopes == ["search"] else { throw denied }
            return try YouTubeSearchApproval.current().apply(secret, method: method, url: url, headers: &headers)
        default: throw denied
        }
        guard roots.contains(where: { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") })
        else { throw denied }
        switch source.id {
        case "paperless", "readwise", "reader": headers["Authorization"] = "Token " + secret
        case "immich", "usda": headers["X-Api-Key"] = secret
        case "aeroapi": headers["X-Apikey"] = secret
        case "zotero": headers["Zotero-API-Key"] = secret
        case "wordpress":
            headers["Authorization"] = try basic(account.subject, secret.replacingOccurrences(of: " ", with: ""))
        case "toggl": headers["Authorization"] = try basic(secret, "api_token")
        case "openalex", "pubmed", "googlebooks":
            let key = ["openalex", "pubmed"].contains(source.id) ? "api_key" : "key"
            guard let value = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw denied }
            let query = parts.percentEncodedQuery.map { $0 + "&" } ?? ""
            parts.percentEncodedQuery = query + key + "=" + value
            guard let absolute = parts.string else { throw denied }
            url = try endpoint.validate(absolute)
        case "trello": headers["Authorization"] = try GroupHTTP.trello(secret).authorization
        case "homehistory", "raindrop", "tmdb", "stripe", "sentry", "mastodon": headers["Authorization"] = "Bearer " + secret
        default: throw denied
        }
    }
}

extension ServiceCredentials {
    /// Check both the request and COPY/MOVE destination under the verified
    /// OCS user's exact namespace. A shared host never shares a service root.
    static func checkDAV(_ scope: DAVScope, endpoint: ServiceEndpoint, target: URL, method: String) throws {
        let url = try endpoint.validate(target.absoluteString)
        guard url.query() == nil else { throw ComponentAdapterError.denied }
        let root = try endpoint.url().path(percentEncoded: false).split(separator: "/")
        let path = url.path(percentEncoded: false).split(separator: "/").dropFirst(root.count).map(String.init)
        if method == "PROPFIND" {
            if path.elementsEqual(scope.home, by: { $0.utf8.elementsEqual($1.utf8) }) { return }
            let principal = DAVRead.root + ["principals", "users", scope.uid]
            if scope.profile != "nextcloud", path == DAVRead.root ||
                path.elementsEqual(principal, by: { $0.utf8.elementsEqual($1.utf8) }) { return }
            return try scope.check(path, versions: scope.profile == "nextcloud")
        }
        switch method {
        case "REPORT": try scope.check(path, collection: true)
        case "GET", "HEAD": try scope.check(path, object: true)
        case "PUT": try scope.checkWritable(path)
        case "OPTIONS" where scope.profile == "nextcloud": try scope.check(path)
        case "OPTIONS" where scope.profile == "caldav": try scope.check(path, collection: true)
        case "DELETE" where scope.profile == "caldav": try scope.check(path, object: true)
        case "MKCOL", "MOVE", "COPY":
            guard scope.profile == "nextcloud", path.count > scope.home.count else { throw ComponentAdapterError.denied }
            try scope.check(path)
        default: throw ComponentAdapterError.denied
        }
    }
}
