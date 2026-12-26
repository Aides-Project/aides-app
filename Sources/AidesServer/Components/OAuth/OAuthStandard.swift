import AidesCore
import Foundation

/// The epoch records *continuous* authorization semantics. Restoring earlier
/// endpoint data in a later trusted revision never restores an old grant.
struct OAuthStandardService: Sendable {
    let profile: OAuthServiceProfile
    let epoch: Int
    let workspace: UUID
    let installation: UUID

    func matches(_ other: Self) -> Bool {
        workspace == other.workspace && installation == other.installation &&
        epoch == other.epoch && profile.semanticDigest == other.profile.semanticDigest
    }

    func validate(_ account: HostAccount) throws {
        guard account.workspace == workspace, account.installation == installation,
              account.entry == profile.entry, profile.permits(account.scopes)
        else { throw ComponentAdapterError.denied }
    }

    func identity(_ proof: OAuthProof) async throws -> String {
        if profile.native {
            try profile.validateNativeRegistration()
            switch profile.id {
            case "trakt": return try await EcoN13.identity(proof,clientID:profile.clientID)
            case "dropbox": return try await EcoN09.identity(proof)
            case "linear": return try await EcoN07.identity(proof)
            case "zoom":
                guard proof.response["api_url"] == nil || proof.response["api_url"] == .string(profile.origin)
                else { throw ComponentAdapterError.denied }
            default: break
            }
        }
        let endpoint = try ServiceEndpoint(official:profile.origin + profile.identityPath)
        let response = try await proof.transport.send(endpoint,url:endpoint.url(),method:"GET",
            headers:["Authorization":"Bearer " + proof.access,"Accept":"application/json"],
            limit:65_536,timeout:15,beforeWrite:proof.check)
        if profile.native { try await proof.check() }
        guard response.status == 200 else {
            if [401,403].contains(response.status) { throw ComponentAdapterError.denied }
            throw ComponentAdapterError.unavailable
        }
        guard Self.isJSON(response),
              let body = try? ComponentJSONDocument.decode(response.body,path:"identity",maxDepth:16),
              body["error"] == nil, let fields = body.objectValue,
              let index = fields.index(forKey:profile.identityField),
              fields[index].key.utf8.elementsEqual(profile.identityField.utf8),
              let subject = fields[index].value.stringValue,
              (try? HostAccount.validate(subject,limit:512)) != nil
        else { throw ComponentAdapterError.denied }
        if profile.native {
            switch profile.id {
            case "airtable":
                guard subject.wholeMatch(of:/usr[A-Za-z0-9]{14}/) != nil,
                      let scopes = body["scopes"]?.arrayValue, scopes.count == proof.requested.count,
                      Set(scopes.compactMap(\.stringValue)) == proof.requested
                else { throw ComponentAdapterError.denied }
            case "zoom":
                guard body["status"] == .string("active"), let tenant = body["account_id"]?.stringValue,
                      tenant.wholeMatch(of:/[A-Za-z0-9_-]{1,128}/) != nil,
                      subject.wholeMatch(of:/[A-Za-z0-9_-]{1,128}/) != nil else { throw ComponentAdapterError.denied }
                return tenant + ":" + subject
            default: break
            }
        }
        return subject
    }

    static func isJSON(_ response: ServiceResponse) -> Bool {
        guard let type = response.headers["content-type"],
              type.lowercased().wholeMatch(of: #/application/json(?:[ \t]*;[ \t]*charset=(?:utf-8|"utf-8"))?[ \t]*/#) != nil
        else { return false }
        return String(data:response.body,encoding:.utf8) != nil
    }
}

extension OAuthProvider {
    static func standardAdapter(_ profile: OAuthServiceProfile, epoch: Int, workspace: UUID,
                                installation: UUID) throws -> OAuthProvider {
        guard profile.isActive, (1...profile.revision).contains(epoch)
        else { throw ComponentAdapterError.denied }
        try profile.validateNativeRegistration()
        let service = OAuthStandardService(profile:profile,epoch:epoch,workspace:workspace,installation:installation)
        return try OAuthProvider(id:profile.id,origin:profile.origin,declaration:profile.declaration,
            authorize:profile.authorizationURL,token:profile.tokenURL,revoke:profile.revocationURL,
            issuer:profile.callbackIssuer,client:.registered(profile.clientID),scopes:Set(profile.scopes.keys),
            rotating:profile.refreshPolicy != .retainIfOmitted,
            parameters:profile.native && profile.id == "dropbox" ? ["token_access_type":"offline"] : [:],
            service:service,
            requested:{ local in
                guard profile.permits(local) else { throw ComponentAdapterError.denied }
                return Set(local.compactMap { profile.scopes[$0] })
            },
            granted:{ response,expected in
                // A refresh token is required on initial authorization. The provider
                // verifies rotation separately for refresh exchanges.
                guard let scope = response["scope"]?.stringValue else { throw ComponentAdapterError.denied }
                let remote = scope.components(separatedBy:" ")
                guard remote.count == expected.count, Set(remote) == expected,
                      profile.refreshPolicy == .retainIfOmitted || response["refresh_token"]?.stringValue != nil
                else { throw ComponentAdapterError.denied }
                return expected
            },verify:service.identity)
    }
}
