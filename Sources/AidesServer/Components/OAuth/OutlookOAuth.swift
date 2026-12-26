import AidesCore
import CryptoKit
import Foundation
import Security

/// Delegated public client only. An absent reviewed registration keeps
/// authorization disabled. The package may supply neither client nor tenant.
enum OutlookOAuth {
    static var reviewed: UUID? {
        TrustedOAuth.registration(.outlook).flatMap { UUID(uuidString:$0.clientID) }
    }
    static let origin = "https://graph.microsoft.com"
    static let login = "https://login.microsoftonline.com"
    static let prefer = ["Prefer": "IdType=\"ImmutableId\""]
    static let permissions: Set<String> = [
        "mail.important", "mail.pending", "mail.today",
        "mail.list","mail.body","mail.attachment","mail.organize","mail.trash","mail.draft",
        "mail.send","mail.sync","mail.agent","mail.local","mail.cloud"
    ]

    static func requested(_ selected: Set<String>) throws -> Set<String> {
        var result: Set<String> = ["openid", "offline_access", "User.Read"]
        if !selected.isDisjoint(with: ["mail.organize","mail.trash","mail.draft"]) {
            result.insert("Mail.ReadWrite")
        } else if !selected.isDisjoint(with: ["mail.body","mail.attachment"]) {
            result.insert("Mail.Read")
        } else if selected.contains("mail.list") {
            result.insert("Mail.ReadBasic")
        }
        if selected.contains("mail.send") {
            // The only send route submits a separately authorized draft.
            guard selected.contains("mail.draft") else { throw ComponentAdapterError.denied }
            result.insert("Mail.Send")
        }
        guard result.count > 3, selected.isSubset(of: permissions) else { throw ComponentAdapterError.denied }
        return result
    }

    static func profile(_ client: UUID?) throws -> OAuthProvider {
        try delegated(client, service:"outlook", permissions:permissions, requested:requested)
    }

    /// Shared Entra identity checks. The registration, redirect path, scope
    /// mapping and vault declaration remain separate for each service.
    static func delegated(_ client: UUID?, service: String, permissions: Set<String>,
                          requested: @escaping @Sendable (Set<String>) throws -> Set<String>) throws -> OAuthProvider {
        guard let client else { throw ComponentAdapterError.unavailable }
        guard (service == "outlook" && permissions == self.permissions)
                || (service == "onedrive" && permissions == OneDriveOAuth.permissions) else {
            throw ComponentAdapterError.denied
        }
        let id = client.uuidString.lowercased()
        return try OAuthProvider(id:service, origin:origin, declaration:service,
            authorize:login + "/common/oauth2/v2.0/authorize", token:login + "/common/oauth2/v2.0/token",
            client:.registered(id), scopes:permissions, parameters:["prompt":"select_account"],
            requested:requested, granted:granted, verify:{ proof in
                try await verifiedSubject(proof, audience:id)
            })
    }

    /// Shared by the separately registered Graph desktop clients. The caller
    /// supplies its own exact external permissions and reviewed audience.
    static func granted(_ body: CJ, expected: Set<String>) throws -> Set<String> {
        // OIDC and offline_access are evidenced by their own tokens.
        guard (try? body.field("refresh_token")) != nil, (try? body.field("id_token")) != nil,
              let scopes = try? body.field("scope") else { throw ComponentAdapterError.denied }
        var granted = Set<String>()
        for scope in scopes.components(separatedBy:" ") {
            let qualified = scope.hasPrefix(origin + "/")
            let value = qualified ? String(scope.dropFirst(origin.count + 1)) : scope
            guard !qualified || (value != "openid" && value != "offline_access"),
                  expected.contains(value), granted.insert(value).inserted
            else { throw ComponentAdapterError.denied }
        }
        return granted.union(["openid","offline_access"])
    }

    static func verifiedSubject(_ proof: OAuthProof, audience: String) async throws -> String {
        let (tenant,object) = try await identity(proof,audience:audience)
        guard proof.subject == "oauth" || proof.subject.hasPrefix(tenant + ":") else { throw ComponentAdapterError.denied }
        let endpoint = try ServiceEndpoint(official:origin + "/v1.0")
        var headers = prefer
        headers["Authorization"] = "Bearer " + proof.access
        let response = try await proof.transport.send(endpoint,
            url:endpoint.url(segments:["me"], query:[.init(name:"$select",value:"id")]),
            method:"GET", headers:headers, limit:16384, beforeWrite:proof.check)
        let graph = try identityJSON(response)
        // Graph /me returns the stable object ID. If Entra also
        // supplied oid, the two proofs must identify the same object.
        guard let user = graph["id"]?.stringValue, user.wholeMatch(of:/[A-Za-z0-9-]{1,128}/) != nil,
              object == nil || object == .string(user) else { throw ComponentAdapterError.denied }
        return tenant + ":" + user
    }

    static func json(_ reply: ServiceResponse, status: Int = 200) throws -> CJ {
        try reply.requireSuccess()
        guard reply.status == status, reply.headers["content-type"]?.lowercased().split(separator:";").first == "application/json",
              let data = try? ComponentJSONDocument.decode(reply.body,path:"provider"),
              data.objectValue != nil, data["error"] == nil else { throw ComponentAdapterError.invalid }
        return data
    }

    // A malformed identity response cannot establish or renew a grant.
    private static func identityJSON(_ response: ServiceResponse) throws -> CJ {
        do { return try json(response) }
        catch ComponentAdapterError.invalid { throw ComponentAdapterError.denied }
    }

    // Graph access tokens are opaque. Validate the ID token issued alongside
    // the access token, with signing certificates from the fixed Entra JWKS.
    private static func identity(_ proof: OAuthProof, audience: String) async throws -> (String,CJ?) {
        let denied = ComponentAdapterError.denied
        let parts = try proof.response.field("id_token").components(separatedBy:".")
        func encoded(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of:"+",with:"-")
                .replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
        }
        func decode(_ text: String) throws -> Data {
            let base = text.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
            guard text.wholeMatch(of:/[A-Za-z0-9_-]+/) != nil,
                  let bytes = Data(base64Encoded:base + String(repeating:"=",count:(4 - base.count % 4) % 4)),
                  encoded(bytes) == text
            else { throw denied }
            return bytes
        }
        let now = Int(Date.now.timeIntervalSince1970)
        guard parts.count == 3, let head = try? ComponentJSONDocument.decode(decode(parts[0]),path:"header"),
              head["alg"] == .string("RS256"), head["crit"] == nil, let kid = head["kid"]?.stringValue,
              !kid.isEmpty, kid.utf8.count <= 256,
              let body = try? ComponentJSONDocument.decode(decode(parts[1]),path:"claims"),
              let tid = body["tid"]?.stringValue, UUID(uuidString:tid)?.uuidString.lowercased() == tid,
              body["iss"] == .string(login + "/" + tid + "/v2.0"), body["aud"] == .string(audience),
              body["ver"] == .string("2.0"), body["sub"]?.stringValue?.isEmpty == false,
              body["azp"] == nil || body["azp"] == .string(audience),
              let nbf = body["nbf"]?.intValue, let exp = body["exp"]?.intValue,
              nbf <= now, exp > now,
              body["iat"] == nil || (body["iat"]?.intValue ?? Int.max) <= now
        else { throw denied }
        if let hash = body["at_hash"] {
            let digest = SHA256.hash(data:Data(proof.access.utf8))
            guard hash == .string(encoded(Data(digest.prefix(16)))) else { throw denied }
        }
        let keys = try ServiceEndpoint(official:login + "/common/discovery/v2.0/keys")
        let response = try await proof.transport.send(keys,url:keys.url(),method:"GET",headers:[:],limit:512 << 10,
                                                     beforeWrite:proof.check)
        let matches = try identityJSON(response)["keys"]?.list.filter { $0["kid"] == .string(kid) }
        guard matches?.count == 1, let key = matches?.first, key["use"] == .string("sig"),
              key["alg"] == nil || key["alg"] == .string("RS256"),
              key["kty"] == .string("RSA"), let issuer = key["issuer"]?.stringValue,
              .string(issuer.replacingOccurrences(of:"{tenantid}",with:tid)) == body["iss"],
              let der = key["x5c"]?.strings.first.flatMap({ Data(base64Encoded:$0) }),
              let certificate = SecCertificateCreateWithData(nil,der as CFData),
              let publicKey = SecCertificateCopyKey(certificate),
              SecKeyVerifySignature(publicKey,.rsaSignatureMessagePKCS1v15SHA256,
                Data((parts[0] + "." + parts[1]).utf8) as CFData,try decode(parts[2]) as CFData,nil)
        else { throw denied }
        return (tid,body["oid"])
    }
}
