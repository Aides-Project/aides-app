import Foundation

/// Shared between the native command planner and the final HTTP boundary.
/// Only the signed client ID changes. The application, version and JSON
/// content type cannot be supplied by component inputs.
enum TraktHTTP {
    static let api = "https://api.trakt.tv"
    static let oauth = ["https://auth.trakt.tv/oauth/token", "https://auth.trakt.tv/oauth/revoke"]
    static let pagination: Set<String> = [
        "x-pagination-page", "x-pagination-limit", "x-pagination-page-count", "x-pagination-item-count"
    ]
    static let required: Set<String> = ["trakt-api-key", "trakt-api-version", "content-type"]

    static func valid(_ fields: [String: String]) -> Bool {
        fields["content-type"] == "application/json" && fields["trakt-api-version"] == "2" &&
        fields["trakt-api-key"]?.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._~-]{0,255}/) != nil
    }

    /// API identity checks occur during OAuth, before a ServiceSession exists.
    /// Never forward a bearer credential to the OAuth exchange or revoke path.
    static func permits(authority: String, url: URL, method: String,
                        headers: [String: String], size: Int?) -> Bool {
        var fields = [String: String]()
        for (key, value) in headers {
            guard fields.updateValue(value, forKey: key.lowercased()) == nil else { return false }
        }
        guard valid(fields), fields["accept"] == nil || fields["accept"] == "application/json" else { return false }
        let allowed = required.union(["accept"])
        switch authority {
        case "api.trakt.tv":
            guard url.absoluteString.hasPrefix(api + "/"), allowed.union(["authorization"]).isSuperset(of: fields.keys),
                  let bearer = fields["authorization"], bearer.hasPrefix("Bearer "), bearer.count > 7 else { return false }
            if method == "GET" { return size == nil && url.path != "/sync/history/remove" }
            return method == "POST" && (size ?? 0) > 0 && url.query == nil &&
                writes[url.path(percentEncoded: true)] != nil
        case "auth.trakt.tv":
            return method == "POST" && (size ?? 0) > 0 && oauth.contains(url.absoluteString) &&
                allowed.isSuperset(of: fields.keys)
        default: return false
        }
    }

    static let writes: [String: (operation: String, action: String)] = [
        "/sync/watchlist": ("add", "update"), "/sync/watchlist/remove": ("remove", "update"),
        "/sync/ratings": ("rate", "update"), "/sync/history": ("watched", "create"),
        "/sync/history/remove": ("undo", "update")
    ]
}
