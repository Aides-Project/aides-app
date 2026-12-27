import AidesCore
import CryptoKit
import Foundation

enum OAuthClient: Sendable {
    case registered(String)
    case dynamic(offlineAccess: Bool, register: @Sendable (String, ServiceTransport, Set<String>) async throws -> String)
}

/// Data for a *trusted* provider adapter only. Never return this to the caller.
/// The verifier must resolve a stable, tenant-qualified identity independently.
struct OAuthProof: Sendable {
    let access: String
    let subject: String
    let scopes: Set<String>
    let requested: Set<String>
    let response: CJ
    let transport: ServiceTransport
    let check: @Sendable () async throws -> Void
}

struct OAuthRegistration: Codable, Equatable, Sendable {
    let client: String
    let profile: String
    // Absent in the original vault format and still absent for built-ins.
    struct Standard: Codable, Equatable, Sendable {
        let revision: Int
        let epoch: Int
        let semanticDigest: String
        let scopes: [String]
    }
    let standard: Standard?
    var verifiedSubject: String?
    var refreshExpiresAt: Int?
    var mastodon: GroupMastodonOAuth.Credential?
}

/// Public desktop clients only, from adapters or a signed workspace snapshot. Neither
/// a component nor a management request can specify endpoints or a client ID.
struct OAuthProvider: Sendable {
    let id: String
    let origin: String
    let declaration: String
    let scopes: Set<String>
    let issuer: String?
    let authorizationURL: String
    let github: GitHubAppOAuth.Client?
    let mcp: MCPAuthorization?
    let ecosystem: EcosystemOAuthReview?
    var connectorEntry: String { github == nil ? id : GitHubAppOAuth.entry }
    private let service: OAuthStandardService?
    var standard: OAuthServiceProfile? { service?.profile }
    var profileEpoch: Int? { service?.epoch }
    /// These interactive flows can start without a user-supplied identifier.
    var verifiesIdentity: Bool { standard != nil || mcp != nil || identityNamespace != nil }
    private var onlineShop: Bool { id == "shopify" && ecosystem?.family == .relay }
    private var trakt: Bool { standard?.native == true && id == "trakt" }
    private var nativeRefreshLifetime: Int? {
        if ecosystem?.family == .xero { return 60 * 86_400 }
        guard standard?.native == true else { return nil }
        switch id {
        case "airtable": return 60 * 86_400
        case "zoom": return 90 * 86_400
        default: return nil
        }
    }

    private let authorization: ServiceEndpoint
    private let token: ServiceEndpoint
    private let revoke: ServiceEndpoint?
    private let client: OAuthClient
    private let rotating: Bool
    private let parameters: [String:String]
    private let requested: @Sendable (Set<String>) throws -> Set<String>
    private let granted: @Sendable (CJ, Set<String>) throws -> Set<String>
    private let verify: @Sendable (OAuthProof) async throws -> String

    init(id: String, origin: String, declaration: String, authorize: String, token: String,
         revoke: String? = nil, issuer: String? = nil, client: OAuthClient,
         scopes: Set<String>, rotating: Bool = true, parameters: [String:String] = [:],
         service: OAuthStandardService? = nil, github: GitHubAppOAuth.Client? = nil,
         mcp: MCPAuthorization? = nil,
         ecosystem: EcosystemOAuthReview? = nil,
         requested: @escaping @Sendable (Set<String>) throws -> Set<String> = { $0 },
         granted: @escaping @Sendable (CJ, Set<String>) throws -> Set<String> = Self.standardScopes,
         verify: @escaping @Sendable (OAuthProof) async throws -> String) throws {
        func endpoint(_ url: String) throws -> ServiceEndpoint {
            let service = try mcp?.endpoint(url) ?? ServiceEndpoint(official:url)
            guard service.scheme == "https" else { throw ComponentAdapterError.invalid }
            return service
        }
        guard id.wholeMatch(of:/[a-z][a-z0-9-]{0,62}/) != nil, PackageContract.validID(declaration),
              origin == "https://" + (try ServiceEndpoint(official:origin)).host, Self.valid(scopes),
              Set(parameters.keys).isSubset(of:["prompt","access_type","response_mode","resource","audience",
                                               "include_granted_scopes","token_access_type"]),
              parameters["token_access_type"] == nil ||
                (id == "dropbox" && service?.profile.native == true && parameters["token_access_type"] == "offline"),
              (parameters["response_mode"] ?? "query") == "query"
        else { throw ComponentAdapterError.invalid }
        if let issuer { _ = try endpoint(issuer) }
        if case .registered(let value) = client { try HostAccount.validate(value,limit:1024) }
        if let service {
            // Only the independently reviewed policy may relax rotation.
            guard rotating == (service.profile.refreshPolicy != .retainIfOmitted)
            else { throw ComponentAdapterError.invalid }
        }
        if let mcp {
            guard service == nil, github == nil, issuer != nil, id == declaration,
                  parameters["resource"]?.utf8.elementsEqual(mcp.resource.utf8) == true,
                  try endpoint(mcp.resource).scheme == "https" else { throw ComponentAdapterError.invalid }
        }
        if let ecosystem {
            guard service == nil, github == nil, mcp == nil, case .registered = client,
                  ecosystem.permits(id:id,origin:origin,declaration:declaration,scopes:scopes)
            else { throw ComponentAdapterError.invalid }
        }
        if id == "xero" {
            // Revocation affects every organisation. Only the separate,
            // explicitly confirmed account retirement may dispatch it.
            guard ecosystem?.family == .xero, case .registered(let value) = client,
                  value == XeroAppLink.clientID, authorize == XeroAppLink.authorize,
                  token == "https://identity.xero.com/connect/token", revoke == nil,
                  issuer == nil, rotating, parameters.isEmpty else { throw ComponentAdapterError.invalid }
        }
        self.ecosystem = ecosystem
        self.mcp = mcp
        self.github = github
        self.service = service
        self.id = id
        self.origin = origin
        self.declaration = declaration
        self.authorizationURL = authorize
        self.authorization = try endpoint(authorize)
        self.token = try endpoint(token)
        self.revoke = try revoke.map(endpoint)
        self.issuer = issuer
        self.client = client
        self.scopes = scopes
        self.rotating = rotating
        self.parameters = parameters
        self.requested = requested
        self.granted = granted
        self.verify = verify
    }

    #if DEBUG && !AIDES_RELEASE_BUILD
    private var testClient: TrustedOAuth.TestClient? {
        TrustedOAuth.TestClient.reserved.first { $0.clientID == registeredClientID && $0.service.rawValue == id }
    }
    #endif

    /// A platform grant can cover several unrelated local actions. Keep the
    /// exact same local ceiling in discovery and every subsequent vault check.
    var offeredScopes: Set<String> {
        #if DEBUG && !AIDES_RELEASE_BUILD
        if let testClient { return scopes.intersection(testClient.local) }
        #endif
        return scopes
    }

    private var googleTestGrant: Bool {
        #if DEBUG && !AIDES_RELEASE_BUILD
        testClient?.googleProject != nil
        #else
        false
        #endif
    }

    func driveReviewValid(_ purpose: GoogleDrivePurpose) -> Bool {
        guard id == purpose.rawValue, declaration == id, origin == purpose.origin,
              standard == nil, scopes == purpose.scopes, verifiesIdentity else { return false }
        return (try? requested(purpose.required)) == Set(GoogleDrivePurpose.providerScopes)
    }

    func sameAuthorization(as other: Self) -> Bool {
        guard id == other.id, origin == other.origin, declaration == other.declaration,
              authorizationURL == other.authorizationURL, issuer == other.issuer, scopes == other.scopes,
              registeredClientID == other.registeredClientID, parameters == other.parameters,
              rotating == other.rotating, mcp == other.mcp, ecosystem == other.ecosystem,
              let tokenURL = try? token.url(), tokenURL == (try? other.token.url()),
              (try? revoke?.url()) == (try? other.revoke?.url())
        else { return false }
        switch (service,other.service) {
        case (nil,nil): return true // The adapter registry is immutable for this coordinator.
        case let (.some(lhs),.some(rhs)): return lhs.matches(rhs)
        default: return false
        }
    }

    private static func valid(_ scopes: Set<String>) -> Bool {
        (1...128).contains(scopes.count) && scopes.allSatisfy {
            (1...256).contains($0.utf8.count) && $0.utf8.allSatisfy { (33...126).contains($0) && ![34,44,92].contains($0) }
        }
    }

    private static func standardScopes(_ response: CJ, requested: Set<String>) throws -> Set<String> {
        guard response["scope"] != nil else { return requested }
        let parts = try response.field("scope").components(separatedBy:" ")
        guard Set(parts).count == parts.count else { throw ComponentAdapterError.denied }
        return Set(parts)
    }

    private func permissions(_ account: HostAccount, cleanup: Bool = false) throws -> Set<String> {
        guard cleanup || ecosystem?.current != false,
              account.origin == origin, account.declaration == declaration, account.method == "oauth",
              account.scopes.isSubset(of:cleanup ? scopes : offeredScopes),
              mcp?.matches(account) ?? (account.endpoint == ecosystem?.endpoint && !account.privateNetwork)
        else { throw ComponentAdapterError.denied }
        if let purpose = GoogleDrivePurpose(rawValue:id) {
            guard account.entry == id, purpose.origin == origin else { throw ComponentAdapterError.denied }
        }
        try service?.validate(account)
        let result = try requested(account.scopes)
        if let ecosystem {
            guard account.entry == id, result == (try ecosystem.requested(account.scopes))
            else { throw ComponentAdapterError.denied }
        }
        guard Self.valid(result) else { throw ComponentAdapterError.denied }
        if service == nil, let route = TrustedOAuth.Service(rawValue:id) {
            // Only an isolated unit-test adapter can run without a selected
            // catalog. Neither release nor a provisioned test build can.
            guard account.entry == id, declaration == id else { throw ComponentAdapterError.denied }
            if TrustedOAuth.buildEnvironment != nil, !cleanup {
                guard case .registered(let value) = client,
                      TrustedOAuth.registration(route)?.permits(client:value, requested:result) == true
                else { throw ComponentAdapterError.denied }
            }
        }
        return result
    }

    /// Bind the trusted configuration to the vault record across app upgrades.
    private func registration(_ value: String, account: HostAccount,
                              preserving prior: OAuthRegistration? = nil, cleanup: Bool = false) throws -> OAuthRegistration {
        try HostAccount.validate(value,limit:1024)
        let kind: String
        switch client {
        case .registered(let fixed):
            guard fixed == value else { throw ComponentAdapterError.denied }
            kind = "registered"
        case .dynamic: kind = "dynamic"
        }
        let remote = try permissions(account,cleanup:cleanup).sorted()
        var fields = try [id, origin, declaration, kind, value,
            authorization.url().absoluteString, token.url().absoluteString, revoke?.url().absoluteString ?? "",
            issuer ?? "", String(rotating), remote.joined(separator:" "), TaskBasis.fingerprint(parameters)]
        if service == nil, let route = TrustedOAuth.Service(rawValue:id) {
            // Local masks may map to the same remote scope. Pin both to one vault
            // row. Keep the legacy Entra fingerprint for unprovisioned fixtures.
            let environment = TrustedOAuth.buildEnvironment
            if environment != nil || (route != .outlook && route != .onedrive) {
                fields += [account.workspace.uuidString,account.installation.uuidString,account.owner.uuidString,
                           account.generation.uuidString,account.scopes.sorted().joined(separator:" ")]
            }
            if let environment { fields.append(environment.rawValue) }
            if route == .cloudflare { fields.append(account.subject) }
        }
        if let github {
            guard account.entry == GitHubAppOAuth.entry, github.clientID == value else { throw ComponentAdapterError.denied }
            fields += [github.digest,account.workspace.uuidString,account.installation.uuidString,
                       account.owner.uuidString,account.generation.uuidString]
        }
        if let mcp {
            fields += [try mcp.digest(),account.workspace.uuidString,account.installation.uuidString,
                       account.owner.uuidString,account.generation.uuidString,account.scopes.sorted().joined(separator:" ")]
        }
        if let ecosystem {
            fields += [try ecosystem.digest(),account.workspace.uuidString,account.installation.uuidString,
                       account.owner.uuidString,account.generation.uuidString,account.scopes.sorted().joined(separator:" ")]
        }
        var trusted: OAuthRegistration.Standard?
        if let service {
            let revision = prior?.standard?.revision ?? service.profile.revision
            guard (service.epoch...service.profile.revision).contains(revision) else { throw ComponentAdapterError.denied }
            trusted = .init(revision:revision,epoch:service.epoch,semanticDigest:service.profile.semanticDigest,scopes:remote)
            fields += [service.workspace.uuidString,service.installation.uuidString,account.owner.uuidString,
                       service.profile.semanticDigest,String(service.epoch)]
            if service.profile.minimumCapability == 2 {
                // Reauthorization keeps the connection ID, but never its
                // grant generation. Bind even aliases of the same remote scope.
                fields += [account.generation.uuidString,account.scopes.sorted().joined(separator:" ")]
            }
        }
        return try OAuthRegistration(client:value,profile:TaskBasis.fingerprint(fields),standard:trusted,
                                     verifiedSubject:verifiesIdentity ? prior?.verifiedSubject : nil,
                                     refreshExpiresAt:github == nil && nativeRefreshLifetime == nil && !googleTestGrant ? nil : prior?.refreshExpiresAt)
    }

    func accepts(_ secret: HostAccountSecret, for account: HostAccount) -> Bool {
        if isMastodon { return GroupMastodonOAuth.accepts(self,secret:secret,account:account) }
        guard let stored = secret.oauth,
              let actual = try? registration(stored.client,account:account,preserving:stored), actual == stored
        else { return false }
        if googleTestGrant && (stored.refreshExpiresAt == nil || secret.refresh == nil) { return false }
        if onlineShop {
            guard secret.refresh == nil, let expiry = secret.expiresAt,
                  expiry <= Int(Date.now.timeIntervalSince1970) + 86_400 else { return false }
        } else if standard?.minimumCapability == 2 || ecosystem != nil {
            guard let refresh = secret.refresh, refresh != secret.access, secret.expiresAt != nil,
                  (try? HostAccount.validate(refresh,limit:32768)) != nil else { return false }
        }
        if github != nil {
            guard GitHubAppOAuth.validSubject(account.subject), stored.verifiedSubject != nil,
                  let expiry = stored.refreshExpiresAt, let accessExpiry = secret.expiresAt,
                  expiry > accessExpiry, secret.refresh?.hasPrefix("ghr_") == true,
                  secret.access.hasPrefix("ghu_") else { return false }
        }
        return matchesSubject(stored,account:account)
    }

    private func matchesSubject(_ stored: OAuthRegistration, account: HostAccount) -> Bool {
        // Pre-existing adapter accounts pin the verified subject in the vault envelope.
        guard let subject = stored.verifiedSubject else { return service == nil && mcp == nil && ecosystem == nil && id != "vercel" }
        return subject.utf8.elementsEqual(account.subject.utf8)
    }

    func deviceRegistration(_ account: HostAccount) throws -> OAuthRegistration {
        guard let github, account.subject == "oauth" else { throw ComponentAdapterError.denied }
        return try registration(github.clientID,account:account)
    }

    func begin(_ account: HostAccount, callback: OAuthCallback,
               transport: ServiceTransport,
               check: @escaping @Sendable () async throws -> Void = {}) async throws -> (URL, OAuthRegistration) {
        try await check()
        try callback.requireProvider(self)
        if isMastodon {
            return try await GroupMastodonOAuth.begin(self,account:account,callback:callback,transport:transport,check:check)
        }
        guard github == nil, (service == nil && mcp == nil && ecosystem == nil) || account.subject == "oauth" else { throw ComponentAdapterError.denied }
        let remote = try permissions(account)
        if id == "xero" { try callback.pinXeroScopes(remote) }
        let value: String
        var requestedScopes = remote
        var fields = parameters
        switch client {
        case .registered(let fixed): value = fixed
        case let .dynamic(offlineAccess, register):
            // Open public clients register only the scopes this login will
            // request. Offline consent adds no resource access to the vault pin.
            if offlineAccess {
                requestedScopes.insert("offline_access")
                fields["prompt"] = "consent"
            }
            if let mcp {
                value = try await mcp.register(callback.redirect,transport,requestedScopes,check:{
                    try await check()
                    try callback.checkActive()
                })
            } else {
                value = try await register(callback.redirect,transport,requestedScopes)
            }
            try await check()
            try callback.requireProvider(self)
        }
        var registration = try registration(value,account:account)
        // Start conservatively at browser handoff. A refresh must never
        // restart the Google External / Testing seven-day consent window.
        if googleTestGrant { registration.refreshExpiresAt = Int(Date.now.timeIntervalSince1970) + 7 * 86_400 }
        fields["client_id"] = value
        fields["response_type"] = "code"
        // Trakt has a single implicit grant. It returns the scope on token
        // exchange but does not define a scope parameter for authorization.
        if !trakt { fields["scope"] = requestedScopes.sorted().joined(separator:standard?.scopeSeparator ?? " ") }
        fields["redirect_uri"] = callback.redirect
        fields["state"] = callback.state
        fields["code_challenge"] = Self.challenge(callback.verifier)
        fields["code_challenge_method"] = "S256"
        let url = try authorization.url(query:fields.map { URLQueryItem(name:$0.key,value:$0.value) })
        return (url,registration)
    }

    static func challenge(_ verifier: String) -> String {
        Data(SHA256.hash(data:Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of:"+",with:"-").replacingOccurrences(of:"/",with:"_")
            .replacingOccurrences(of:"=",with:"")
    }

    static func formBody(_ fields: [String:String]) -> Data {
        func encode(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters:.alphanumerics.union(CharacterSet(charactersIn:"-._~")))!
        }
        let body = fields.map { encode($0.key) + "=" + encode($0.value) }.joined(separator:"&")
        return Data(body.utf8)
    }

    private func post(_ endpoint: ServiceEndpoint, fields: [String:String],
                      transport: ServiceTransport, beforeWrite: (@Sendable () async throws -> Void)? = nil) async throws -> ServiceResponse {
        if trakt {
            guard let client = fields["client_id"], client == TraktAppLink.clientID,
                  fields["client_secret"] == nil else { throw ComponentAdapterError.denied }
            return try await transport.send(endpoint,url:endpoint.url(),method:"POST",
                headers:["Content-Type":"application/json","Accept":"application/json",
                         "trakt-api-key":client,"trakt-api-version":"2"],
                body:JSONEncoder().encode(fields),limit:131_072,timeout:15,beforeWrite:beforeWrite)
        }
        return try await transport.send(endpoint,url:endpoint.url(),method:"POST",
            headers:["Content-Type":"application/x-www-form-urlencoded","Accept":"application/json"],
            body:Self.formBody(fields),limit:131_072,timeout:15,beforeWrite:beforeWrite)
    }

    enum Grant {
        case code(String, OAuthCallback)
        case refresh(String)
    }

    func exchange(_ grant: Grant, account: HostAccount, registration: OAuthRegistration,
                  transport: ServiceTransport,
                  check: @escaping @Sendable () async throws -> Void = {}) async throws -> HostAccountSecret {
        try await exchange(grant,account:account,registration:registration,transport:transport,
                           beforeRefreshWrite:nil,check:check)
    }

    func exchange(_ grant: Grant, account: HostAccount, registration: OAuthRegistration,
                  transport: ServiceTransport, beforeRefreshWrite: (@Sendable () async throws -> Void)?,
                  check: @escaping @Sendable () async throws -> Void) async throws -> HostAccountSecret {
        if isMastodon {
            return try await GroupMastodonOAuth.exchange(self,grant:grant,account:account,registration:registration,
                                                         transport:transport,check:check)
        }
        guard try self.registration(registration.client,account:account,preserving:registration) == registration else {
            throw ComponentAdapterError.denied
        }
        // Device grants are neither authorization codes nor refreshable via
        // the general token exchange path. Require the durable one-use claim.
        if github != nil {
            guard case .refresh(let old) = grant, let beforeRefreshWrite,
                  registration.verifiedSubject == account.subject,
                  (registration.refreshExpiresAt ?? 0) > Int(Date.now.timeIntervalSince1970)
            else { throw ComponentAdapterError.denied }
            do {
                let pair = try await GitHubDeviceFlow.refresh(clientID:registration.client,previous:old,
                    transport:transport,beforeWrite:beforeRefreshWrite,check:check)
                return try await GitHubAppOAuth.verify(pair,registration:registration,account:account,
                                                        transport:transport,check:check)
            } catch GitHubDeviceFlow.Failure.denied { throw ComponentAdapterError.denied }
            catch GitHubDeviceFlow.Failure.expired { throw ComponentAdapterError.denied }
        }
        let remote = try permissions(account)
        var fields = ["client_id":registration.client]
        // RFC 8707. Keep the reviewed MCP audience on both exchanges.
        // Fastmail's authorization-only resource parameter stays separate.
        fields["resource"] = mcp?.resource
        switch grant {
        case let .code(code,callback):
            try callback.requireProvider(self)
            guard registration.verifiedSubject == nil, (service == nil && mcp == nil && ecosystem == nil) || account.subject == "oauth"
            else { throw ComponentAdapterError.denied }
            fields["grant_type"] = "authorization_code"
            fields["code"] = code
            fields["code_verifier"] = callback.verifier
            fields["redirect_uri"] = callback.redirect
        case .refresh(let old):
            guard !onlineShop, matchesSubject(registration,account:account) else { throw ComponentAdapterError.denied }
            if nativeRefreshLifetime != nil || googleTestGrant {
                guard let expiry = registration.refreshExpiresAt, expiry > Int(Date.now.timeIntervalSince1970)
                else { throw ComponentAdapterError.denied }
            }
            fields["grant_type"] = "refresh_token"
            fields["refresh_token"] = old
            if trakt { fields["redirect_uri"] = TraktAppLink.redirect }
            // Entra refresh tokens can cover earlier consents. Ask only for
            // this connection's scopes and verify the returned set again.
            if id == "outlook" || id == "onedrive" || ecosystem?.family == .microsoft {
                fields["scope"] = remote.sorted().joined(separator:" ")
            }
        }
        try await check()
        let start = Int(Date.now.timeIntervalSince1970)
        let reply = try await post(token,fields:fields,transport:transport,beforeWrite:beforeRefreshWrite ?? check)
        guard let body = try? ComponentJSONDocument.decode(reply.body,path:"token") else {
            throw ComponentAdapterError.unavailable
        }
        if case .code = grant, [400,401,403].contains(reply.status),
           id == "outlook" || id == "onedrive" || ecosystem?.family == .microsoft, let refusal = EntraRefusal.token(body) {
            throw refusal
        }
        if [400,401].contains(reply.status), body["error"] == .string("invalid_grant") {
            // A Fastmail admin lock can make a grant temporarily invalid.
            // Quarantine the claim for withdrawal, never for another refresh.
            if id == "fastmail", case .refresh = grant,
               !OAuthStandardService.isJSON(reply) || (body["temporary"] != nil && body["temporary"] != .bool(false)) {
                throw ComponentAdapterError.unavailable
            }
            throw ComponentAdapterError.denied
        }
        guard reply.status == 200 else { throw ComponentAdapterError.unavailable }
        do {
            guard (service == nil && mcp == nil && ecosystem == nil && id != "fastmail") || OAuthStandardService.isJSON(reply)
            else { throw ComponentAdapterError.denied }
            try await check()
            return try await verified(body,grant:grant,account:account,registration:registration,
                                      remote:remote,start:start,transport:transport,check:check)
        } catch {
            // The issuer may have minted a grant even when its principal,
            // scope, or local authorization no longer passes validation.
            var refresh = body["refresh_token"]?.stringValue
            if case .refresh(let previous) = grant, !rotating, body["refresh_token"] == nil {
                refresh = previous
            }
            let outcome = await revokeGrant(access:body["access_token"]?.stringValue,refresh:refresh,
                                            registration:registration,transport:transport)
            if error is OAuthInterruptedRotation { throw OAuthInterruptedRotation(outcome:outcome) }
            throw error
        }
    }

    private func verified(_ body: CJ, grant: Grant, account: HostAccount, registration: OAuthRegistration,
                          remote: Set<String>, start: Int, transport: ServiceTransport,
                          check: @escaping @Sendable () async throws -> Void) async throws -> HostAccountSecret {
        // Airtable documents exactly one trailing space in token_type.
        // Do not trim arbitrary text or relax validation for other clients.
        let airtableBearer = standard?.native == true && id == "airtable" && body["token_type"] == .string("Bearer ")
        guard body["error"] == nil, airtableBearer || body["token_type"]?.text.lowercased() == "bearer",
              let access = body["access_token"]?.stringValue, let duration = body["expires_in"]?.intValue,
              (1...315_360_000).contains(duration), try granted(body,remote) == remote
        else { throw ComponentAdapterError.denied }
        var refresh = body["refresh_token"]?.stringValue
        if case .refresh(let old) = grant {
            // Retention is for an absent field, never a malformed field.
            // Dedicated adapters may also permit an explicitly repeated token.
            if !rotating, body["refresh_token"] == nil {
                refresh = old
            } else {
                guard let refresh, (!rotating && service == nil) || refresh != old
                else { throw ComponentAdapterError.denied }
            }
            if service != nil || ecosystem != nil, access == old { throw ComponentAdapterError.denied }
        }
        if onlineShop {
            guard duration <= 86_400, body["refresh_token"] == nil else { throw ComponentAdapterError.denied }
        } else if service != nil || ecosystem != nil {
            guard let refresh, refresh != access else { throw ComponentAdapterError.denied }
        }
        guard body["refresh_token"] == nil || refresh != nil else { throw ComponentAdapterError.denied }
        try HostAccount.validate(access,limit:32768)
        if let refresh { try HostAccount.validate(refresh,limit:32768) }
        var verified = registration
        if googleTestGrant {
            guard let refresh, refresh != access, let deadline = registration.refreshExpiresAt,
                  deadline > start, deadline <= start + 7 * 86_400 else { throw ComponentAdapterError.denied }
            if let ttl = body["refresh_token_expires_in"] {
                guard let seconds = ttl.intValue, seconds > 0 else { throw ComponentAdapterError.denied }
                verified.refreshExpiresAt = start + min(seconds,deadline - start)
            }
        }
        if let lifetime = nativeRefreshLifetime {
            let ttl = body["refresh_expires_in"] ?? .int(lifetime)
            guard let seconds = ttl.intValue, min(lifetime,seconds) > duration else { throw ComponentAdapterError.denied }
            verified.refreshExpiresAt = start + min(lifetime,seconds)
        }
        let proof = OAuthProof(access:access,subject:account.subject,scopes:account.scopes,
                               requested:remote,response:body,transport:transport,check:check)
        let subject = try await verify(proof)
        if verifiesIdentity, case .code = grant, account.subject == "oauth" {
            guard ![access,refresh,body["id_token"]?.stringValue].compactMap({ $0 }).contains(where:{
                !$0.isEmpty && subject.contains($0)
            }) else { throw ComponentAdapterError.denied }
            verified.verifiedSubject = subject
        } else if !subject.utf8.elementsEqual(account.subject.utf8) {
            throw ComponentAdapterError.denied
        }
        return try HostAccountSecret(access:access,refresh:refresh,expiresAt:start + duration,oauth:verified)
    }

    func withdraw(_ secret: HostAccountSecret, for account: HostAccount,
                  transport: ServiceTransport) async -> String {
        if isMastodon {
            return await GroupMastodonOAuth.withdraw(self,secret:secret,account:account,transport:transport)
        }
        // A login can fail before the verified subject replaces the placeholder.
        // The exact original registration still pins this cleanup destination.
        guard let registration = secret.oauth,
              let expected = try? self.registration(registration.client,account:account,preserving:registration,cleanup:true),
              expected == registration else { return "unconfirmed" }
        return await revokeGrant(access:secret.access,refresh:secret.refresh,registration:registration,transport:transport)
    }

    private func revokeGrant(access: String?, refresh: String?, registration: OAuthRegistration,
                             transport: ServiceTransport) async -> String {
        // Trakt (JSON) and public PKCE Zoom (form) revoke the access
        // token with client_id. Never substitute a refresh token.
        if trakt || (standard?.native == true && id == "zoom") {
            guard let revoke, let access, (try? HostAccount.validate(access,limit:32768)) != nil
            else { return "unconfirmed" }
            return await Task {
                let fields = ["client_id":registration.client,"token":access]
                guard let response = try? await post(revoke,fields:fields,transport:transport),
                      acceptsWithdrawal(response,usedAccess:true) else { return "unconfirmed" }
                return "accepted"
            }.value
        }
        // Todoist's two documented revocation endpoints require a client
        // secret. Never send a public client's refresh token to either one.
        if standard?.native == true, id == "todoist" { return "unsupported" }
        if standard?.native == true, id == "dropbox" {
            guard let access, (try? HostAccount.validate(access,limit:32768)) != nil else { return "unconfirmed" }
            return await Task { await EcoN09.revoke(access,transport:transport) }.value
        }
        guard let revoke else { return "unsupported" }
        // Even a malformed success response can contain one usable token.
        let validRefresh = refresh.flatMap { (try? HostAccount.validate($0,limit:32768)) != nil ? $0 : nil }
        // Revoking a Vercel access token also cancels its paired refresh
        // token. The reverse is not documented for public clients.
        let useAccess = id == "vercel" && access.map { (try? HostAccount.validate($0,limit:32768)) != nil } == true
        guard let token = useAccess ? access : (validRefresh ?? access),
              (try? HostAccount.validate(token,limit:32768)) != nil else { return "unconfirmed" }
        let fields = ["client_id":registration.client,"token":token,
                      "token_type_hint":useAccess || validRefresh == nil ? "access_token" : "refresh_token"]
        // Local cancellation must not suppress cleanup of an issued credential.
        return await Task {
            guard let response = try? await post(revoke,fields:fields,transport:transport),
                  acceptsWithdrawal(response,usedAccess:useAccess) else { return "unconfirmed" }
            return "accepted"
        }.value
    }

    func acceptsWithdrawal(_ response: ServiceResponse, usedAccess: Bool) -> Bool {
        guard response.status == 200 else { return false }
        if standard?.native == true, id == "airtable" { return false }
        if trakt {
            guard usedAccess else { return false }
            if response.body.isEmpty { return true }
            guard OAuthStandardService.isJSON(response),
                  let value = try? ComponentJSONDocument.decode(response.body,path:"withdraw") else { return false }
            return value == .object([:])
        }
        if standard?.native == true, id == "zoom" {
            guard usedAccess, OAuthStandardService.isJSON(response),
                  let value = try? ComponentJSONDocument.decode(response.body,path:"withdraw") else { return false }
            return value == .object(["status":.string("success")])
        }
        // Keep the v1 status-only contract. For v2 and dedicated providers
        // never treat an HTML interstitial or error payload as acceptance.
        guard standard?.minimumCapability == 2 || mcp != nil || ecosystem != nil || id == "cloudflare" ||
              ComponentOAuthService(rawValue:id) != nil else { return true }
        if id == "vercel", !usedAccess { return false }
        if response.body.isEmpty { return true }
        guard OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body,path:"withdraw") else { return false }
        return value == .object([:]) || value == .object(["success":.bool(true)])
    }
}

extension OAuthProvider {
    var registeredClientID: String? {
        if case .registered(let value) = client { return value }
        return nil
    }
}
