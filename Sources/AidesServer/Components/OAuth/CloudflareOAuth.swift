import AidesCore
import Foundation

/// Public desktop client, provisioned only after reviewing the platform's
/// /oauth/scopes identifiers and the exact loopback and rotation behaviour.
/// The subject identifies the selected Cloudflare account across rotations.
enum CloudflareOAuth {
    static let required: Set<String> = ["account.read", "zone.read"]
    private static let remote: [String:Set<String>] = [
        "account.read": ["account-settings.read"], "zone.read": ["zone.read"], "dns.read": ["dns.read"]
    ]

    static func externalScopes(_ local: Set<String>) -> [String] {
        Set(local.flatMap { remote[$0] ?? [] }).union(["offline_access"]).sorted()
    }

    static var reviewed: TrustedOAuth.Registration? { TrustedOAuth.registration(.cloudflare) }

    static func trusted(_ package: InstalledComponent, installation: UUID) -> Bool {
        guard package.installation == installation, package.generation != nil,
              let source = package.github, source.official, source.repositoryID == 1507975324,
              source.repository == "Aides-Project/comp-cloudflare", package.manifest.id == "cloudflare",
              source.version == package.manifest.version, source.digest == package.digest,
              source.digest == package.source else { return false }
        return true
    }

    static func validateAccount(_ account: HostAccount, in state: ServerState) throws {
        guard account.declaration == "cloudflare", account.origin == CloudflareService.origin,
              account.endpoint == nil, !account.privateNetwork, CloudflareService.validID(account.subject),
              !account.scopes.isEmpty, account.scopes.isSubset(of:CloudflareService.permissions)
        else { throw ComponentAdapterError.denied }
        // Preserve scoped API tokens, including previously bound connector entries.
        if account.method == "token" { return }
        guard account.method == "oauth", account.entry == "cloudflare",
              required.isSubset(of:account.scopes), account.scopes.isSubset(of:remote.keys),
              let package = state.installed?[account.installation.uuidString],
              trusted(package,installation:account.installation) else { throw ComponentAdapterError.denied }
    }

    static func profile(_ registration: TrustedOAuth.Registration?) throws -> OAuthProvider? {
        guard let registration else { return nil }
        let map = registration.remoteScopes
        guard registration.review.service == .cloudflare, registration.valid(now:.now),
              required.isSubset(of:map.keys), map.allSatisfy({ remote[$0.key] == $0.value })
        else { throw ComponentAdapterError.invalid }
        return try adapter(clientID:registration.clientID, map:map)
    }

    /// Even when a client is withdrawn, its previous pinned grant can be
    /// revoked at the fixed endpoint. This path never issues new credentials.
    static func withdrawRetired(_ secret: HostAccountSecret, for account: HostAccount,
                                transport: ServiceTransport) async -> String {
        guard let client = secret.oauth?.client, account.entry == "cloudflare",
              CloudflareService.validID(account.subject),
              let provider = try? adapter(clientID:client, map:remote)
        else { return "unconfirmed" }
        return await provider.withdraw(secret,for:account,transport:transport)
    }

    private static func adapter(clientID: String, map: [String:Set<String>]) throws -> OAuthProvider {
        guard CloudflareService.validID(clientID) else { throw ComponentAdapterError.invalid }
        return try OAuthProvider(
            id: "cloudflare", origin: CloudflareService.origin, declaration: "cloudflare",
            authorize: "https://dash.cloudflare.com/oauth2/auth",
            token: "https://dash.cloudflare.com/oauth2/token",
            revoke: "https://dash.cloudflare.com/oauth2/revoke",
            client: .registered(clientID), scopes: Set(map.keys),
            requested: { selected in
                guard required.isSubset(of:selected), selected.isSubset(of:map.keys)
                else { throw ComponentAdapterError.denied }
                return Set(selected.flatMap { map[$0] ?? [] }).union(["offline_access"])
            }, granted: { response, expected in
                // Do not infer a full grant from a missing or partial response.
                guard let scope = response["scope"]?.stringValue,
                      let refresh = response["refresh_token"]?.stringValue, !refresh.isEmpty,
                      refresh != response["access_token"]?.stringValue else { throw ComponentAdapterError.denied }
                let names = scope.components(separatedBy:" ")
                guard names.count == expected.count, Set(names) == expected else { throw ComponentAdapterError.denied }
                return expected
            }, verify: { proof in
                guard CloudflareService.validID(proof.subject) else { throw ComponentAdapterError.denied }
                // Account settings read proves the exact account. Access to
                // each selected zone is checked separately on the service path.
                let endpoint = try ServiceEndpoint(official: CloudflareService.base)
                let url = try endpoint.url(segments: ["accounts", proof.subject])
                let response = try await proof.transport.send(endpoint, url: url, method: "GET",
                    headers: ["Authorization": "Bearer " + proof.access, "Accept":"application/json"],
                    limit: 131_072, beforeWrite: proof.check)
                if response.status == 401 || response.status == 403 { throw ComponentAdapterError.denied }
                guard response.status == 200 else { throw ComponentAdapterError.unavailable }
                let body = try ComponentJSONDocument.decode(response.body, path: "account")
                guard body["success"] == .bool(true), body["errors"] == .array([]),
                      body["result"]?["id"] == .string(proof.subject) else { throw ComponentAdapterError.denied }
                return proof.subject
            })
    }
}
