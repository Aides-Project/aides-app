import AidesCore
import Foundation

enum FastmailOAuth {
    static let permissions: Set<String> = [
        "mail.important", "mail.pending", "mail.today",
        "mail.list", "mail.body", "mail.attachment", "mail.organize", "mail.trash",
        "mail.folderRename", "mail.folderDelete", "mail.draft", "mail.send", "mail.sync", "mail.agent", "mail.local", "mail.cloud"
    ]

    static func profile() throws -> OAuthProvider {
        let origin = JMAPSession.origin
        return try OAuthProvider(
            id: "fastmail", origin: origin, declaration: "fastmail",
            authorize: origin + "/oauth/authorize", token: origin + "/oauth/refresh",
            revoke: origin + "/oauth/revoke", issuer: origin, client: .dynamic(register),
            scopes: permissions, parameters: ["resource": origin + "/jmap/session"],
            requested: { permissions in
                guard !permissions.isDisjoint(with: ["mail.list", "mail.body", "mail.attachment",
                    "mail.folderRename", "mail.folderDelete", "mail.organize", "mail.trash", "mail.draft", "mail.send"]) else { throw ComponentAdapterError.denied }
                var scopes: Set<String> = [JMAPSession.core, JMAPSession.mail]
                if permissions.contains("mail.send") { scopes.insert(JMAPSession.submission) }
                return scopes
            }, verify: { proof in
                guard proof.response["refresh_token"]?.stringValue != nil,
                      proof.response["scope"]?.stringValue != nil else { throw ComponentAdapterError.denied }
                return try await JMAPClient.verify(access: proof.access, transport: proof.transport,
                                                  submission: proof.scopes.contains("mail.send"), check: proof.check)
            })
    }

    private static func register(_ callback: String, _ transport: ServiceTransport) async throws -> String {
        // The open public client profile registers the loopback URI without
        // the port. Authorization and code exchange use the exact listener.
        guard let port = URLComponents(string: callback)?.port, (1...65535).contains(port),
              callback == "http://127.0.0.1:\(port)/oauth/fastmail" else { throw ComponentAdapterError.denied }
        let redirect = "http://127.0.0.1/oauth/fastmail"
        let endpoint = try ServiceEndpoint(official: JMAPSession.origin + "/oauth/register")
        // Registration describes supported scopes. Only the user's selected
        // permissions determine the authorization request above.
        let scopes = [JMAPSession.core, JMAPSession.mail, JMAPSession.submission, "offline_access"]
        let registration: CJ = .object([
            "redirect_uris": .array([.string(redirect)]), "token_endpoint_auth_method": .string("none"),
            "grant_types": .array([.string("authorization_code"), .string("refresh_token")]),
            "response_types": .array([.string("code")]), "scope": .string(scopes.joined(separator: " ")),
            "client_name": .string("Aides"), "client_uri": .string("https://aides.dev/"),
            "logo_uri": .string("https://aides.dev/brand/mark.svg"),
            "tos_uri": .string("https://github.com/Aides-Project/aides-app/blob/main/LICENSE"),
            "policy_uri": .string("https://aides.dev/privacy"), "software_id": .string("dev.aides.desktop"),
            "software_version": .string(AidesVersion.current)
        ])
        let reply = try await transport.send(endpoint, url: endpoint.url(), method: "POST",
            headers: ["Content-Type":"application/json", "Accept":"application/json"],
            body: JSONEncoder().encode(registration), limit: 65_536, timeout: 15)
        let document = try JMAPSession.json(reply, status: 201)
        guard document["redirect_uris"] == registration["redirect_uris"],
              document["token_endpoint_auth_method"] == .string("none"),
              document["response_types"] == registration["response_types"],
              Set(document["grant_types"]?.strings ?? []) == ["authorization_code", "refresh_token"],
              let registered = document["scope"]?.stringValue,
              Set(registered.split(separator: " ").map(String.init)) == Set(scopes),
              document["client_secret"] == nil, document["client_secret_expires_at"] == nil,
              document["dpop_bound_access_tokens"] != .bool(true), document["error"] == nil
        else { throw ComponentAdapterError.denied }
        return try document.field("client_id")
    }
}
