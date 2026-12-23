import AidesCore
import Foundation

/// The account administrator must register a public PKCE client and confirm
/// exact loopback support and the scope names from the OAuth scopes endpoint.
/// Never accept an ID, scope map or authorization origin from the package.
enum CloudflareOAuth {
    struct Registration {
        let clientID: String
        let remoteScopes: [String: Set<String>]
    }

    static let reviewed: Registration? = nil

    static func profile(_ registration: Registration?) throws -> OAuthProvider? {
        guard let registration else { return nil }
        let map = registration.remoteScopes
        guard map["account.read"] != nil,
              Set(map.keys).isSubset(of: CloudflareService.permissions),
              map.values.allSatisfy({ !$0.isEmpty && $0.allSatisfy { name in
                  name.wholeMatch(of: /[a-z0-9_-]+(\.[a-z0-9_-]+)+/) != nil
              } }) else { throw ComponentAdapterError.invalid }
        return try OAuthProvider(
            id: "cloudflare", origin: CloudflareService.origin, declaration: "cloudflare",
            authorize: "https://dash.cloudflare.com/oauth2/auth",
            token: "https://dash.cloudflare.com/oauth2/token",
            revoke: "https://dash.cloudflare.com/oauth2/revoke",
            client: .registered(registration.clientID), scopes: Set(map.keys),
            requested: { selected in
                guard selected.contains("account.read") else { throw ComponentAdapterError.denied }
                return Set(selected.flatMap { map[$0] ?? [] }).union(["offline_access"])
            }, verify: { proof in
                guard CloudflareService.validID(proof.subject) else { throw ComponentAdapterError.denied }
                let endpoint = try ServiceEndpoint(official: CloudflareService.base)
                let url = try endpoint.url(segments: ["accounts", proof.subject])
                let response = try await proof.transport.send(endpoint, url: url, method: "GET",
                    headers: ["Authorization": "Bearer " + proof.access], limit: 131_072, beforeWrite: proof.check)
                if response.status == 401 || response.status == 403 { throw ComponentAdapterError.denied }
                guard response.status == 200 else { throw ComponentAdapterError.unavailable }
                let body = try ComponentJSONDocument.decode(response.body, path: "account")
                guard body["success"] == .bool(true), body["errors"]?.list.isEmpty != false,
                      let id = body["result"]?["id"]?.stringValue, id == proof.subject
                else { throw ComponentAdapterError.denied }
                return id
            })
    }
}
