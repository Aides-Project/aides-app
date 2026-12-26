import AidesCore
import Foundation

/// A reviewed third-party MCP connector needs a confidential upstream client.
/// The workspace speaks S256 to a separate, approved issuer. Only the issuer
/// can post the connector secret, authenticate the user and introspect grants.
/// The resulting *access* token is only for the official MCP root.
struct HubSpotReview: Sendable {
    enum Check: Hashable, CaseIterable, Sendable {
        case installer, adminApproval, delegatedAccess, distribution, residency
        case discovery, relay, pkce, introspection, readOnly, descriptors, withdrawal
    }

    static let resource = "https://mcp.hubspot.com"
    static let id = "hubspot"
    static let identity = "get_user_details"
    enum Tool: String, CaseIterable, Sendable {
        case schema = "discover_hubspot_schema"
        case search = "search_crm_objects"
        case objects = "get_crm_objects"
    }

    // No test defaults, runtime profile injection or customer-provided URLs.
    // A changed registration, grant mapping or descriptor requires a fresh
    // reviewed revision (and thus a separate issuer and vault fingerprint).
    private static let production: Self? = nil
    #if DEBUG && !AIDES_RELEASE_BUILD && AIDES_OAUTH_TESTING
    private static let testing: Self? = nil
    #endif

    static var installed: Self? {
        #if DEBUG && !AIDES_RELEASE_BUILD && AIDES_OAUTH_TESTING
        guard let row = testing, row.isTest,
              row.gateway != production?.gateway, row.clientID != production?.clientID else { return nil }
        return row.current ? row : nil
        #elseif DEBUG && !AIDES_RELEASE_BUILD
        return nil
        #else
        guard let row = production, !row.isTest, row.current else { return nil }
        return row
        #endif
    }

    let repositoryID: Int
    let gateway: String
    let clientID: String
    let isTest: Bool
    let revision: Int
    let expires: Date
    let checks: Set<Check>
    let pins: [String:String]

    var issuer: String {
        gateway + "/oauth/v1/" + (isTest ? "testing" : "production") + "/hubspot/" + String(revision)
    }

    var current: Bool {
        let tools = Set(Tool.allCases.map(\.rawValue) + [Self.identity])
        return repositoryID > 0 && revision > 0 && expires > .now && checks == Set(Check.allCases) &&
            gateway.wholeMatch(of:#/https://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}/#) != nil &&
            !gateway.hasSuffix(".hubspot.com") && gateway != "https://hubspot.com" &&
            clientID.wholeMatch(of:/[A-Za-z0-9_-]{8,128}/) != nil &&
            Set(pins.keys) == tools && Set(pins.values).count == tools.count &&
            pins.values.allSatisfy { $0.wholeMatch(of:/[a-f0-9]{64}/) != nil }
    }

    func authorization() throws -> MCPAuthorization {
        guard current else { throw ComponentAdapterError.unavailable }
        return try MCPAuthorization(id:Self.id, resource:Self.resource, issuer:issuer,
            authorize:issuer + "/authorize", token:issuer + "/token", revoke:issuer + "/revoke",
            client:.registered(clientID), scopes:["read":"read"],
            review:.init(component:Self.id, repositoryID:repositoryID))
    }

    static func split(_ subject: String) throws -> (portal: String, user: String) {
        guard let pair = subject.wholeMatch(of:/([1-9][0-9]{0,18}):([1-9][0-9]{0,18})/) else {
            throw ComponentAdapterError.denied
        }
        return (String(pair.1), String(pair.2))
    }

    func validate(_ body: CJ, requested: Set<String>) throws -> String {
        let mcp = try authorization()
        try mcp.validateGrant(body, requested:requested)
        guard requested == ["read"], let fields = body.objectValue,
              Set(fields.keys) == ["iss","aud","scope","token_type","expires_in","access_token","refresh_token","sub"],
              body["iss"] == .string(issuer), body["aud"] == .string(Self.resource),
              body["token_type"] == .string("Bearer"),
              let seconds = body["expires_in"]?.intValue, (1...86_400).contains(seconds),
              let refresh = body["refresh_token"]?.stringValue, refresh.wholeMatch(of:/[A-Za-z0-9_-]{43}/) != nil,
              let subject = body["sub"]?.stringValue else { throw ComponentAdapterError.denied }
        _ = try Self.split(subject)
        return subject
    }

    /// Upstream discovery is checked by the confidential issuer. Its desktop
    /// endpoints and client ID are pinned here, never taken from discovery.
    func profile(for review: MCPAuthorization) throws -> OAuthProvider {
        guard try review == authorization() else { throw ComponentAdapterError.denied }
        return try OAuthProvider(id:Self.id, origin:Self.resource, declaration:Self.id,
            authorize:review.authorize, token:review.token, revoke:review.revoke, issuer:issuer,
            client:.registered(clientID), scopes:["read"], parameters:["resource":Self.resource],
            mcp:review, requested:{ scopes in
                guard scopes == ["read"], current else { throw ComponentAdapterError.denied }
                return scopes
            }, granted:{ body, scopes in
                _ = try validate(body, requested:scopes)
                return scopes
            }, verify:{ proof in
                try await proof.check()
                return try validate(proof.response, requested:proof.requested)
            })
    }
}
