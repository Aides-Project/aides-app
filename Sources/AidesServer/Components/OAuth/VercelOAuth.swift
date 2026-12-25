import AidesCore
import Foundation

/// Sign in with Vercel authenticates a user. API Permissions are a separate
/// private-beta approval in the dashboard, never OAuth scope strings.
enum VercelOAuth {
    static let authorize = "https://vercel.com/oauth/authorize"
    private static let token = "https://api.vercel.com/login/oauth/token"
    static let identityScopes: Set<String> = ["openid", "offline_access"]
    #if DEBUG
    @TaskLocal static var reviewed: TrustedOAuth.Registration? = TrustedOAuth.registration(.vercel)
    #else
    static let reviewed = TrustedOAuth.registration(.vercel)
    #endif

    static func trusted(_ package: InstalledComponent, installation: UUID) -> Bool {
        guard package.installation == installation, package.generation != nil, package.manifest.id == "vercel",
              let source = package.github, source.official, source.repositoryID == 1507977433,
              source.repository == "Aides-Project/comp-vercel", source.version == package.manifest.version,
              source.digest == package.digest, source.digest == package.source else { return false }
        return true
    }

    static func permits(_ selected: Set<String>) -> Bool {
        selected.contains("project.read") && (!selected.contains("events.read") || selected.contains("deployments.read"))
    }

    static func profile(_ registration: TrustedOAuth.Registration?) throws -> OAuthProvider? {
        guard let registration else { return nil }
        let keys = Set(registration.remoteScopes.keys)
        let client = registration.clientID
        guard registration.review.service == .vercel, registration.valid(now:.now)
        else { throw ComponentAdapterError.invalid }
        return try OAuthProvider(
            id: "vercel", origin: VercelService.origin, declaration: "vercel",
            authorize: authorize, token: token, revoke: token + "/revoke",
            client: .registered(client), scopes: keys, parameters: ["prompt":"consent"],
            requested: { selected in
                guard permits(selected), selected.isSubset(of:keys) else { throw ComponentAdapterError.denied }
                return identityScopes
            }, granted: { body, requested in
                guard let scope = body["scope"]?.stringValue,
                      scope.components(separatedBy:" ").sorted() == requested.sorted(),
                      let refresh = body["refresh_token"]?.stringValue, refresh != body["access_token"]?.stringValue
                else { throw ComponentAdapterError.denied }
                return requested
            }, verify: { proof in
                try await subject(proof, client:client)
            })
    }

    /// Verify the actual bearer at its issuing server on login and every
    /// rotation. Never use an unverified ID-token payload, email or team name.
    private static func subject(_ proof: OAuthProof, client: String) async throws -> String {
        let endpoint = try ServiceEndpoint(official:token + "/introspect")
        let reply = try await proof.transport.send(endpoint, url:endpoint.url(), method:"POST",
            headers:["Content-Type":"application/x-www-form-urlencoded", "Accept":"application/json"],
            body:OAuthProvider.formBody(["token":proof.access]), limit:32_768, timeout:15, beforeWrite:proof.check)
        try await proof.check()
        try reply.requireSuccess()
        guard reply.status == 200, OAuthStandardService.isJSON(reply),
              let body = try? ComponentJSONDocument.decode(reply.body,path:"introspection"),
              body["active"] == .bool(true), body["error"] == nil,
              body["client_id"] == .string(client), body["iss"] == .string("https://vercel.com"),
              body["token_type"]?.stringValue?.lowercased() == "bearer",
              let expiry = body["exp"]?.intValue, expiry > Int(Date.now.timeIntervalSince1970),
              let user = body["sub"]?.stringValue, validUser(user)
        else { throw ComponentAdapterError.denied }
        return user
    }

    static func validUser(_ id: String) -> Bool {
        id != "oauth" && id.wholeMatch(of:/[A-Za-z0-9]{1,96}/) != nil
    }
}
