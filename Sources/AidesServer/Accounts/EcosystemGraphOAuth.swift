import Foundation

/// Independently reviewed delegated clients for human-initiated Graph access.
/// Registration inputs are part of the host build, never package or RPC data.
enum EcosystemGraphOAuth {
    enum Product: String, CaseIterable, Sendable {
        case outlookcalendar, mstodo, onenote

        var component: String {
            switch self {
            case .outlookcalendar: "calendar"
            case .mstodo: "tasks"
            case .onenote: "notes"
            }
        }

        var permissions: [String:String] {
            switch self {
            case .outlookcalendar: ["read":"Calendars.Read", "write":"Calendars.ReadWrite"]
            case .mstodo: ["read":"Tasks.Read", "write":"Tasks.ReadWrite"]
            case .onenote: ["read":"Notes.Read", "write":"Notes.ReadWrite"]
            }
        }
    }

    struct Registration: Sendable {
        let product: Product
        let environment: TrustedOAuth.Environment
        let client: UUID
        let repositoryID: Int
        let reviewNumber: Int
        let checks: Set<TrustedOAuth.Check>
        let scopes: Set<String>
    }

    // Keep a product absent until the public client, both temporary loopback
    // ports, delegated consent, withdrawal and distribution review all pass.
    private static let production: [Registration] = []
    #if DEBUG && !AIDES_RELEASE_BUILD
    private static let testing: [Registration] = []
    #endif

    private static let requiredChecks: Set<TrustedOAuth.Check> = [
        .publicClient, .loopbackPKCE, .identity, .refresh, .revocation, .distribution,
        .humanOnly, .regionalAccess, .adminAccess, .delegated, .scopeMapping, .apiPermissions
    ]
    private static let required: Set<String> = ["openid","offline_access","User.Read"]

    static var installed: [OAuthProvider] {
        guard let environment = TrustedOAuth.buildEnvironment else { return [] }
        var registrations = production.filter { $0.environment == .production }
        #if DEBUG && !AIDES_RELEASE_BUILD
        registrations += testing.filter { $0.environment == .testing }
        #endif
        let legacy = (TrustedOAuth.testing + TrustedOAuth.production).compactMap {
            UUID(uuidString:$0.registration.clientID)
        }
        return providers(registrations, in:environment, reserved:Set(legacy))
    }

    /// Ambiguous clients or service bindings disable only the affected rows.
    static func providers(_ registrations: [Registration], in environment: TrustedOAuth.Environment,
                          reserved: Set<UUID>) -> [OAuthProvider] {
        registrations.compactMap { row in
            guard row.environment == environment, !reserved.contains(row.client),
                  registrations.count(where:{ $0.client == row.client }) == 1,
                  registrations.count(where:{ $0.product == row.product && $0.environment == environment }) == 1,
                  !registrations.contains(where:{ $0.product != row.product && $0.repositoryID == row.repositoryID })
            else { return nil }
            return try? profile(row)
        }
    }

    private static func profile(_ row: Registration) throws -> OAuthProvider {
        let client = row.client.uuidString.lowercased()
        let id = row.product.rawValue
        let permissions = row.product.permissions.filter { row.scopes.contains($0.value) }
        guard row.checks == requiredChecks, client != "00000000-0000-0000-0000-000000000000",
              (1...999_999_999_999).contains(row.reviewNumber),
              permissions["read"] != nil, required.union(permissions.values) == row.scopes
        else { throw ComponentAdapterError.invalid }
        let review = try EcosystemOAuthReview(family:.microsoft,component:row.product.component,
            repositoryID:row.repositoryID,scopeMap:permissions,requiredScopes:required,
            reviewID:"\(id).\(row.environment.rawValue).\(row.reviewNumber)")
        let login = OutlookOAuth.login + "/common/oauth2/v2.0/"
        return try OAuthProvider(id:id,origin:OutlookOAuth.origin,declaration:id,
            authorize:login + "authorize",token:login + "token",client:.registered(client),
            scopes:Set(permissions.keys),rotating:true,parameters:["prompt":"select_account"],
            ecosystem:review,requested:{ selected in
                // Every mutation also needs a scoped preview and read-back.
                guard selected.contains("read") else { throw ComponentAdapterError.denied }
                return try review.requested(selected)
            },granted:OutlookOAuth.granted,verify:{ proof in
                try await OutlookOAuth.verifiedSubject(proof,audience:client)
            })
    }
}
