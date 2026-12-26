import AidesCore
import Foundation

extension GroupMastodonOAuth {
    static func exchange(_ provider: OAuthProvider, grant: OAuthProvider.Grant, account: HostAccount,
                         registration: OAuthRegistration, transport: ServiceTransport,
                         check: @escaping Check) async throws -> HostAccountSecret {
        let endpoint = try site(account)
        guard case let .code(code,callback) = grant, callback.onClient, account.subject == "oauth",
              opaque(code), provider.sameAuthorization(as:try profile(account)),
              let credential = registration.mastodon, credential.callbackDigest == (try binding(callback)),
              registration == (try record(account,client:registration.client,credential:credential))
        else { throw ComponentAdapterError.denied }
        let active: Check = {
            try await check()
            try callback.requireProvider(provider)
        }
        try await active()
        let params = ["client_id":registration.client,"client_secret":credential.secret,
                      "redirect_uri":callback.redirect,"grant_type":"authorization_code",
                      "code_verifier":callback.verifier,"code":code]
        let response = try await transport.send(endpoint,url:endpoint.url(segments:["oauth","token"]),
            method:"POST",headers:formHeaders,body:OAuthProvider.formBody(params),limit:65_536,timeout:15,beforeWrite:active)
        guard response.status == 200, OAuthStandardService.isJSON(response),
              let value = try? ComponentJSONDocument.decode(response.body,path:"mastodon",maxDepth:8),
              let access = value["access_token"]?.stringValue, opaque(access),
              access != credential.secret, access != registration.client, access != code, access != callback.verifier
        else { throw ComponentAdapterError.denied }
        do {
            try await active()
            let scopes = try requested(account.scopes)
            // Mastodon access tokens have no automatic expiry or refresh
            // grants. Never turn a different token model into an infinite one.
            guard value["error"] == nil, value["errors"] == nil, value["token_type"]?.stringValue?.lowercased() == "bearer",
                  value["refresh_token"] == nil, value["expires_in"] == nil, value["expires_at"] == nil,
                  value["id_token"] == nil,
                  let parts = value["scope"]?.stringValue?.components(separatedBy:" "),
                  parts.count == scopes.count, Set(parts) == scopes else { throw ComponentAdapterError.denied }
            let reply = try await transport.send(endpoint,
                url:endpoint.url(segments:["api","v1","accounts","verify_credentials"]),method:"GET",
                headers:["Accept":"application/json","Authorization":"Bearer " + access],
                limit:262_144,timeout:15,beforeWrite:active)
            try await active()
            let subject = try identity(document(reply,failure:.instance),site:endpoint)
            let verified = try record(account,client:registration.client,credential:credential,subject:subject,access:access)
            return try HostAccountSecret(access:access,oauth:verified)
        } catch {
            // A canceled or over-privileged grant may already exist remotely.
            _ = await revoke(access,registration:registration,site:endpoint,transport:transport)
            throw error
        }
    }

    static func identity(_ body: CJ, site: ServiceEndpoint) throws -> String {
        guard let id = body["id"]?.stringValue, id.wholeMatch(of:/[1-9][0-9]{0,19}/) != nil,
              let username = body["username"]?.stringValue,
              username.wholeMatch(of:/[A-Za-z0-9_]{1,128}/) != nil, body["acct"] == .string(username),
              body["url"] == .string("https://" + site.host + "/@" + username),
              body["suspended"] == nil || body["suspended"] == .bool(false),
              body["moved"] == nil || body["moved"] == .null
        else { throw ComponentAdapterError.denied }
        return site.host + ":" + id
    }

    static func accepts(_ provider: OAuthProvider, secret: HostAccountSecret, account: HostAccount) -> Bool {
        account.subject != "oauth" && bound(provider,secret:secret,account:account)
    }

    /// Before publication a failed attempt still bears the placeholder
    /// subject. Allow only cleanup against its original, pinned registration.
    private static func bound(_ provider: OAuthProvider, secret: HostAccountSecret, account: HostAccount) -> Bool {
        guard secret.refresh == nil, secret.refreshPending == nil, secret.expiresAt == nil,
              let registration = secret.oauth, let credential = registration.mastodon,
              let subject = registration.verifiedSubject, let expected = try? profile(account),
              provider.sameAuthorization(as:expected),
              let pin = try? record(account,client:registration.client,credential:credential,
                                    subject:subject,access:secret.access) else { return false }
        return pin == registration
    }

    static func withdraw(_ provider: OAuthProvider, secret: HostAccountSecret, account: HostAccount,
                         transport: ServiceTransport) async -> String {
        guard bound(provider,secret:secret,account:account), let registration = secret.oauth,
              let endpoint = try? site(account) else { return "unconfirmed" }
        return await revoke(secret.access,registration:registration,site:endpoint,transport:transport)
    }

    private static func revoke(_ access: String, registration: OAuthRegistration, site: ServiceEndpoint,
                               transport: ServiceTransport) async -> String {
        guard let credential = registration.mastodon else { return "unconfirmed" }
        let params = ["client_id":registration.client,"client_secret":credential.secret,"token":access]
        return await Task {
            guard let response = try? await transport.send(site,url:site.url(segments:["oauth","revoke"]),
                method:"POST",headers:formHeaders,body:OAuthProvider.formBody(params),limit:8192,timeout:15),
                  response.status == 200 else { return "unconfirmed" }
            if response.body.isEmpty { return "accepted" }
            guard OAuthStandardService.isJSON(response),
                  let reply = try? ComponentJSONDocument.decode(response.body,path:"mastodon",maxDepth:4),
                  reply == .object([:]) else { return "unconfirmed" }
            return "accepted"
        }.value
    }
}
