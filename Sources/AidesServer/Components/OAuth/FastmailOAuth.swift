import AidesCore
import Foundation

enum FastmailOAuth {
    // New registrations need verified public policies, separate grants and
    // evidence that deletion requests cover all managed copies within the
    // provider deadline, including after discontinuation. Existing grants
    // still need rotation and disconnection during that review.
    private static let publicRegistrationReviewed = false

    static func allowsRegistration(_ transport: ServiceTransport) -> Bool {
        #if DEBUG
        if transport.isLoopbackTest { return true }
        #endif
        return publicRegistrationReviewed
    }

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
            revoke: origin + "/oauth/revoke", issuer: origin, client: .dynamic(offlineAccess: true, register: register),
            scopes: permissions, parameters: ["resource": origin + "/jmap/session"],
            requested: { permissions in
                guard !permissions.isDisjoint(with: ["mail.list", "mail.body", "mail.attachment",
                    "mail.folderRename", "mail.folderDelete", "mail.organize", "mail.trash", "mail.draft", "mail.send"]) else { throw ComponentAdapterError.denied }
                var scopes: Set<String> = [JMAPSession.core, JMAPSession.mail]
                if permissions.contains("mail.send") { scopes.insert(JMAPSession.submission) }
                return scopes
            }, granted: { body, _ in
                // Old grants may omit the offline marker. Never infer that
                // access is renewable from the marker alone.
                guard let refresh = body["refresh_token"]?.stringValue, !refresh.isEmpty else {
                    throw ComponentAdapterError.denied
                }
                return try scopes(body).subtracting(["offline_access"])
            }, verify: { proof in
                return try await JMAPClient.verify(access: proof.access, transport: proof.transport,
                                                  submission: proof.scopes.contains("mail.send"), check: proof.check)
            })
    }

    private static func scopes(_ document: CJ) throws -> Set<String> {
        guard let value = document["scope"]?.stringValue else { throw ComponentAdapterError.denied }
        let names = value.components(separatedBy: " ")
        guard !names.contains(""), names.count == Set(names).count else { throw ComponentAdapterError.denied }
        return Set(names)
    }

    private static func register(_ callback: String, _ transport: ServiceTransport,
                                 _ requested: Set<String>) async throws -> String {
        guard allowsRegistration(transport) else { throw ComponentAdapterError.unavailable }
        // The open public client profile registers the loopback URI without
        // the port. Authorization and code exchange use the exact listener.
        guard let port = URLComponents(string: callback)?.port, (1...65535).contains(port),
              callback == "http://127.0.0.1:\(port)/oauth/fastmail" else { throw ComponentAdapterError.denied }
        let redirect = "http://127.0.0.1/oauth/fastmail"
        let endpoint = try ServiceEndpoint(official: JMAPSession.origin + "/oauth/register")
        let registration: CJ = .object([
            "redirect_uris": .array([.string(redirect)]), "token_endpoint_auth_method": .string("none"),
            "grant_types": .array([.string("authorization_code"), .string("refresh_token")]),
            "response_types": .array([.string("code")]), "scope": .string(requested.sorted().joined(separator: " ")),
            "client_name": .string("Aides"), "client_uri": .string("https://aides.dev/"),
            "logo_uri": .string("https://aides.dev/brand/mark.png"),
            "tos_uri": .string("https://aides.dev/terms"),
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
              document["grant_types"]?.arrayValue?.count == 2,
              Set(document["grant_types"]?.strings ?? []) == ["authorization_code", "refresh_token"],
              try scopes(document) == requested,
              ["client_name","client_uri","logo_uri","tos_uri","policy_uri","software_id"].allSatisfy({
                  document[$0] == registration[$0]
              }),
              document["client_secret"] == nil, document["client_secret_expires_at"] == nil,
              document["dpop_bound_access_tokens"] == nil || document["dpop_bound_access_tokens"] == .bool(false),
              document["error"] == nil
        else { throw ComponentAdapterError.denied }
        return try document.field("client_id")
    }
}
