import AidesCore
import Foundation

extension GitHubAppOAuth {
    struct Client: Sendable {
        let app: TrustedOAuth.GitHub
        let clientID: String
        let digest: String
        let identityDomain: String
        let permissions: Set<String>

        init(_ registration: TrustedOAuth.Registration?) throws {
            guard let registration, registration.review.service == .github,
                  registration.scopes == ["offline_access"], let app = registration.github,
                  app.appID > 0, app.permissions["metadata"] == "read"
            else { throw ComponentAdapterError.unavailable }
            var allowed: Set<String> = []
            if app.permissions["checks"] == "read" { allowed.insert("checks.read") }
            if ["read","write"].contains(app.permissions["pull_requests"]) { allowed.insert("pulls.read") }
            if app.permissions["pull_requests"] == "write" { allowed.insert("pulls.write") }
            guard !allowed.isEmpty else { throw ComponentAdapterError.unavailable }
            self.app = app
            clientID = registration.clientID
            permissions = allowed
            // A permissions or display update requires fresh consent, but
            // must not prevent reauthorizing the same stable GitHub user.
            identityDomain = try TaskBasis.fingerprint([id,registration.environment.rawValue,clientID,String(app.appID)])
            digest = try TaskBasis.fingerprint([id,registration.environment.rawValue,clientID,String(app.appID),
                app.owner,app.slug,app.name,TaskBasis.fingerprint(app.permissions)])
        }

        var presentation: [String:CJ] {
            ["deviceFlow":.bool(true), "appName":.string(app.name), "appOwner":.string(app.owner),
             "appID":.int(app.appID), "appSlug":.string(app.slug), "semanticDigest":.string(digest),
             "origin":.string(origin), "declaration":.string(declaration)]
        }
    }

    static func profile() throws -> OAuthProvider {
        let client = try Client(reviewed)
        // The desktop permissions are a local ceiling. GitHub grants no
        // OAuth scopes. Repository selection must still check live membership.
        return try OAuthProvider(id:id,origin:origin,declaration:declaration,
            authorize:GitHubDeviceFlow.verificationURL,token:"https://github.com/login/oauth/access_token",
            client:.registered(client.clientID),scopes:client.permissions,github:client,
            verify:{ _ in throw ComponentAdapterError.denied })
    }

    static func verify(_ pair: GitHubDeviceFlow.Tokens, registration: OAuthRegistration, account: HostAccount,
                       transport: ServiceTransport, check: @escaping @Sendable () async throws -> Void) async throws -> HostAccountSecret {
        let actor = try await GitHubAppAPI(access:pair.access,transport:transport,check:check).user()
        try await check()
        var bound = registration
        if let previous = registration.verifiedSubject {
            guard previous == account.subject, previous == actor.subject else { throw ComponentAdapterError.denied }
        } else {
            guard account.subject == "oauth" else { throw ComponentAdapterError.denied }
            bound.verifiedSubject = actor.subject
        }
        bound.refreshExpiresAt = pair.refreshExpiresAt
        return try HostAccountSecret(access:pair.access,refresh:pair.refresh,expiresAt:pair.expiresAt,oauth:bound)
    }
}

extension GitHubDeviceFlow.Failure {
    var payload: CJ {
        let reason = switch self {
        case .denied: "denied"
        case .expired: "expired"
        case .unavailable: "unavailable"
        case .disabled: "disabled"
        case .rateLimited: "rateLimited"
        case .invalid: "invalid"
        }
        return .object(["failure":.string(reason)])
    }
}
