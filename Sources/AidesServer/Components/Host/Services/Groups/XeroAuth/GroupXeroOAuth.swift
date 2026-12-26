import AidesCore
import Foundation

/// Xero PKCE has no shared secret. HTTPS return ownership, the public client,
/// distribution and official package identity are reviewed as one registration.
enum GroupXeroOAuth {
    struct Registration: Sendable {
        enum Check: CaseIterable, Sendable {
            case client, associatedDomain, granularPermissions, dataUse, distribution
        }
        let clientID: String
        let repositoryID: Int
        let revision: Int
        let testing: Bool
        let checks: Set<Check>
        let expires: Date

        var current: Bool {
            guard XeroAppLink.clientID == clientID, clientID.wholeMatch(of:/[A-F0-9]{32}/) != nil,
                  repositoryID > 0, revision > 0, checks == Set(Check.allCases),
                  expires.timeIntervalSince1970.isFinite, expires > .now else { return false }
            #if DEBUG
            return testing
            #else
            return !testing
            #endif
        }
    }

    #if DEBUG
    @TaskLocal static var fixture: Registration?
    #endif

    private static var registration: Registration? {
        #if DEBUG
        return fixture
        #else
        // Requires a verified official repository, PKCE app and signed HTTPS return.
        return nil
        #endif
    }

    static var installed: [OAuthProvider] {
        guard let registration, let provider = try? profile(registration) else { return [] }
        return [provider]
    }

    static func profile(_ row: Registration) throws -> OAuthProvider {
        guard row.current else { throw ComponentAdapterError.denied }
        let environment = row.testing ? "testing" : "production"
        let review = try EcosystemOAuthReview(family:.xero,component:"xero",repositoryID:row.repositoryID,
            scopeMap:XeroAppLink.scopeMap,requiredScopes:XeroAppLink.requiredScopes,
            reviewID:"xero." + environment + "." + String(row.revision),expiresAt:row.expires)
        // A failed or superseded sign-in must never disconnect other tenants.
        // Deliberately omit the generic automatic token revocation endpoint.
        return try OAuthProvider(id:"xero",origin:XeroAppLink.origin,declaration:"xero",
            authorize:XeroAppLink.authorize,token:XeroGrant.issuer + "/connect/token",
            client:.registered(row.clientID),scopes:Set(XeroAppLink.scopeMap.keys),
            rotating:true,ecosystem:review,requested:{ selected in
                guard selected.contains("invoices.read") else { throw ComponentAdapterError.denied }
                return try review.requested(selected)
            },granted:{ reply,requested in
                guard row.current else { throw ComponentAdapterError.denied }
                try XeroGrant.check(reply,client:row.clientID,requested:requested)
                return requested
            },verify:{ proof in
                let subject = try await XeroGrant.identity(proof)
                guard row.current else { throw ComponentAdapterError.denied }
                return subject
            })
    }

    /// Explicit account-wide retirement only. Revoking a refresh token removes
    /// *all* of this user's connections to the application. Ordinary unbinding,
    /// lost refresh races and per-organisation removals must not invoke it.
    static func withdraw(_ prior: HostAccountSecret, for account: HostAccount, provider: OAuthProvider,
                         transport: ServiceTransport,
                         beforeWrite: @escaping @Sendable () async throws -> Void = {}) async -> String {
        guard provider.id == "xero", provider.ecosystem?.family == .xero,
              provider.origin == XeroAppLink.origin, provider.accepts(prior,for:account),
              let client = provider.registeredClientID, client == XeroAppLink.clientID,
              let refresh = prior.refresh, prior.refreshPending != true, !prior.refreshExpired,
              refresh.wholeMatch(of:#/[A-Za-z0-9._~+/-]{1,32768}={0,2}/#) != nil
        else { return "unconfirmed" }
        let basic = Data((client + ":").utf8).base64EncodedString()
        do {
            let target = try ServiceEndpoint(official:XeroGrant.issuer + "/connect/revocation")
            let response = try await transport.send(target,url:target.url(),method:"POST",
                headers:["Authorization":"Basic " + basic,"Content-Type":"application/x-www-form-urlencoded"],
                body:OAuthProvider.formBody(["token":refresh]),limit:4096,timeout:15,beforeWrite:beforeWrite)
            guard response.status == 200, response.body.isEmpty else { return "unconfirmed" }
            return "accepted"
        } catch { return "unconfirmed" }
    }
}
