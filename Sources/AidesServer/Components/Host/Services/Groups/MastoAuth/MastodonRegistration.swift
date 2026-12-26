import AidesCore
import Foundation

extension GroupMastodonOAuth {
    typealias Check = @Sendable () async throws -> Void

    static func document(_ reply: ServiceResponse, failure: Failure) throws -> CJ {
        if reply.status == 429 { throw Failure.rateLimited }
        guard reply.status == 200, OAuthStandardService.isJSON(reply),
              let body = try? ComponentJSONDocument.decode(reply.body,path:"mastodon",maxDepth:24),
              body.objectValue != nil, body["error"] == nil, body["errors"] == nil else { throw failure }
        return body
    }

    static func checkInstance(_ info: CJ, site: ServiceEndpoint) throws {
        guard info["domain"] == .string(site.host) else { throw Failure.instance }
        guard let version = info["version"]?.stringValue,
              version.wholeMatch(of:/[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,5}(?:[-+][A-Za-z0-9._+-]{1,96})?/) != nil
        else { throw Failure.version }
        let parts = version.split(separator:".")
        guard let major = Int(parts[0]), let minor = Int(parts[1]),
              major > 4 || (major == 4 && minor >= 3) else { throw Failure.version }
    }

    /// Discovery can confirm known, exact absolute URLs. It cannot choose
    /// the destinations for credentials, registration or the user's browser.
    static func checkMetadata(_ info: CJ, site: ServiceEndpoint, scopes: Set<String>) throws {
        let base = "https://" + site.host
        guard info["issuer"] == .string(base + "/") || info["issuer"] == .string(base),
              info["authorization_endpoint"] == .string(base + "/oauth/authorize"),
              info["token_endpoint"] == .string(base + "/oauth/token"),
              info["revocation_endpoint"] == .string(base + "/oauth/revoke"),
              info["app_registration_endpoint"] == .string(base + "/api/v1/apps"),
              info["authorization_response_iss_parameter_supported"] == nil ||
                info["authorization_response_iss_parameter_supported"] == .bool(false)
        else { throw Failure.metadata }

        func supports(_ field: String, _ expected: Set<String>) -> Bool {
            guard let list = info[field]?.arrayValue, (1...512).contains(list.count) else { return false }
            let values = Set(list.compactMap(\.stringValue))
            return values.count == list.count && values.isSuperset(of:expected)
        }
        guard supports("code_challenge_methods_supported",["S256"]),
              supports("response_types_supported",["code"]),
              supports("grant_types_supported",["authorization_code"]),
              supports("token_endpoint_auth_methods_supported",["client_secret_post"]),
              info["response_modes_supported"] == nil || supports("response_modes_supported",["query"])
        else { throw Failure.metadata }
        guard supports("scopes_supported",scopes) else { throw Failure.scopes }
    }

    static func opaque(_ value: String) -> Bool {
        value.wholeMatch(of:/[A-Za-z0-9_-]{16,512}/) != nil
    }

    static func binding(_ callback: OAuthCallback) throws -> String {
        try TaskBasis.fingerprint([callback.state,callback.redirect,OAuthProvider.challenge(callback.verifier)])
    }

    /// The coordinator assigns the final account ID when publishing. Its
    /// grant generation, installation and custodian are pinned before login.
    static func record(_ account: HostAccount, client: String, credential: Credential,
                       subject: String? = nil, access: String? = nil) throws -> OAuthRegistration {
        let endpoint = try site(account)
        guard opaque(client), opaque(credential.secret), !client.contains(credential.secret),
              (subject == nil) == (access == nil),
              credential.callbackDigest.wholeMatch(of:/[0-9a-f]{64}/) != nil
        else { throw ComponentAdapterError.denied }
        if let subject, let access {
            guard validSubject(subject,host:endpoint.host),
                  account.subject == "oauth" || account.subject == subject,
                  opaque(access), access != credential.secret, access != client,
                  ![access,client,credential.secret].contains(where:{ subject.contains($0) })
            else { throw ComponentAdapterError.denied }
        } else if account.subject != "oauth" { throw ComponentAdapterError.denied }
        let fields = ["mastodon.1",endpoint.host,client,credential.secret,credential.callbackDigest,
                      account.workspace.uuidString,account.owner.uuidString,account.installation.uuidString,
                      account.generation.uuidString,account.scopes.sorted().joined(separator:" "),
                      try requested(account.scopes).sorted().joined(separator:" "),subject ?? "",access ?? ""]
        return OAuthRegistration(client:client,profile:try TaskBasis.fingerprint(fields),standard:nil,
                                 verifiedSubject:subject,mastodon:credential)
    }

    static func begin(_ provider: OAuthProvider, account: HostAccount, callback: OAuthCallback,
                      transport: ServiceTransport, check: @escaping Check) async throws -> (URL,OAuthRegistration) {
        let endpoint = try site(account)
        guard account.subject == "oauth", callback.onClient, provider.sameAuthorization(as:try profile(account))
        else { throw ComponentAdapterError.denied }
        let active: Check = {
            try await check()
            try callback.requireProvider(provider)
        }
        try await active()
        let scopes = try requested(account.scopes)
        let scope = scopes.sorted().joined(separator:" ")
        let instance = try await transport.send(endpoint,url:endpoint.url(segments:["api","v2","instance"]),
            method:"GET",headers:["Accept":"application/json"],limit:524_288,timeout:15,beforeWrite:active)
        try await active()
        try checkInstance(document(instance,failure:.instance),site:endpoint)
        let discovery = try await transport.send(endpoint,
            url:endpoint.url(segments:[".well-known","oauth-authorization-server"]),method:"GET",
            headers:["Accept":"application/json"],limit:65_536,timeout:15,beforeWrite:active)
        try await active()
        try checkMetadata(document(discovery,failure:.metadata),site:endpoint,scopes:scopes)

        let fields = ["client_name":"Aides","redirect_uris":callback.redirect,"scopes":scope]
        let response = try await transport.send(endpoint,url:endpoint.url(segments:["api","v1","apps"]),
            method:"POST",headers:formHeaders,body:OAuthProvider.formBody(fields),limit:65_536,timeout:15,beforeWrite:active)
        try await active()
        let app = try document(response,failure:.registration)
        guard app["name"] == .string("Aides"),
              app["redirect_uris"] == .array([.string(callback.redirect)]),
              app["redirect_uri"] == nil || app["redirect_uri"] == .string(callback.redirect),
              app["client_secret_expires_at"] == nil || app["client_secret_expires_at"] == .int(0),
              let allowed = app["scopes"]?.arrayValue, allowed.count == scopes.count,
              Set(allowed.compactMap(\.stringValue)) == scopes,
              let client = app["client_id"]?.stringValue, let secret = app["client_secret"]?.stringValue,
              opaque(client), opaque(secret), !client.contains(secret)
        else { throw Failure.registration }
        let credential = Credential(secret:secret,callbackDigest:try binding(callback))
        let registration = try record(account,client:client,credential:credential)
        let query = ["client_id":client,"redirect_uri":callback.redirect,"state":callback.state,
                     "code_challenge":OAuthProvider.challenge(callback.verifier),"code_challenge_method":"S256",
                     "response_type":"code","scope":scope]
        let url = try endpoint.url(segments:["oauth","authorize"],query:query.map { URLQueryItem(name:$0.key,value:$0.value) })
        return (url,registration)
    }

    static let formHeaders = ["Accept":"application/json","Content-Type":"application/x-www-form-urlencoded"]
}
