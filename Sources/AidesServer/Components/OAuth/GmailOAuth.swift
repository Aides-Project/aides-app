import AidesCore
import Foundation

/// Human-operated Gmail only. Never share a client, project, credential,
/// callback, grant or transport route with an AI application.
enum GmailOAuth {
    // No reviewed registration or confirmation of permitted client purpose.
    // The same gate controls both the registry and the service dispatcher.
    static let reviewedDesktopClient: String? = nil
    static let installed = try? profile(reviewedDesktopClient)
    static let origin = "https://gmail.googleapis.com"
    static let prefix = "https://www.googleapis.com/auth/"
    static let permissions: Set<String> = [
        "mail.list","mail.body","mail.attachment","mail.organize","mail.trash",
        "mail.folderRename","mail.folderDelete","mail.draft","mail.send"
    ]

    static func requested(_ selected: Set<String>) throws -> Set<String> {
        guard !selected.isEmpty, selected.isSubset(of:permissions) else { throw ComponentAdapterError.denied }
        var remote: Set<String> = ["openid"]
        if !selected.isDisjoint(with:["mail.draft","mail.send"]) { remote.insert(prefix + "userinfo.email") }
        if !selected.isDisjoint(with:["mail.organize","mail.trash"]) {
            remote.insert(prefix + "gmail.modify")
            return remote
        }
        if !selected.isDisjoint(with:["mail.folderRename","mail.folderDelete"]) { remote.insert(prefix + "gmail.labels") }
        if !selected.isDisjoint(with:["mail.list","mail.body","mail.attachment"]) { remote.insert(prefix + "gmail.readonly") }
        if selected.contains("mail.draft") { remote.insert(prefix + "gmail.compose") }
        else if selected.contains("mail.send") { remote.insert(prefix + "gmail.send") }
        return remote
    }

    static func profile(_ client: String?) throws -> OAuthProvider {
        guard let client, client.wholeMatch(of:/[0-9]+-[A-Za-z0-9_-]+\.apps\.googleusercontent\.com/) != nil
        else { throw ComponentAdapterError.unavailable }
        return try OAuthProvider(id:"gmail",origin:origin,declaration:"gmail",
            authorize:"https://accounts.google.com/o/oauth2/v2/auth",token:"https://oauth2.googleapis.com/token",
            revoke:"https://oauth2.googleapis.com/revoke",issuer:"https://accounts.google.com",
            client:.registered(client),
            scopes:permissions,rotating:false,
            parameters:["access_type":"offline","prompt":"select_account consent","include_granted_scopes":"false"],
            requested:requested,granted:{ body,_ in
                let scopes = try body.field("scope").components(separatedBy:" ").map {
                    $0 == "email" ? prefix + "userinfo.email" : $0
                }
                guard Set(scopes).count == scopes.count else { throw ComponentAdapterError.denied }
                return Set(scopes)
            },verify:{ proof in
                let info = try await userInfo(proof.access,transport:proof.transport,beforeWrite:proof.check)
                if proof.requested.contains(prefix + "userinfo.email") { _ = try address(info) }
                return try info.field("sub")
            })
    }

    static func json(_ reply: ServiceResponse) throws -> CJ {
        try reply.requireSuccess()
        guard reply.status == 200, reply.headers["content-type"]?.lowercased().split(separator:";").first == "application/json",
              let body = try? JSONDecoder().decode(CJ.self,from:reply.body), body.objectValue != nil, body["error"] == nil
        else { throw ComponentAdapterError.invalid }
        return body
    }

    static func userInfo(_ access: String, transport: ServiceTransport,
                         beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        let endpoint = try ServiceEndpoint(official:"https://openidconnect.googleapis.com/v1/userinfo")
        let result = try await transport.send(endpoint,url:endpoint.url(),method:"GET",
            headers:["Authorization":"Bearer " + access],limit:16384,beforeWrite:beforeWrite)
        let info = try json(result)
        guard try info.field("sub").wholeMatch(of:/[A-Za-z0-9_-]{1,255}/) != nil else { throw ComponentAdapterError.denied }
        return info
    }

    static func address(_ info: CJ) throws -> String {
        guard info["email_verified"] == .bool(true) else { throw ComponentAdapterError.denied }
        return try MailCompose.address(info.field("email"))
    }
}
