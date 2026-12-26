import AidesCore
import Foundation

/// Dropbox resource grants are for one private subfolder of one account's
/// default home namespace. A display name, path or shared link is never a grant.
struct DropboxRoot: Sendable {
    let subject, namespace, folder: String
    var selector: String { [subject, namespace, folder].joined(separator: "/") }

    static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /id:[A-Za-z0-9_-]{1,128}/) != nil
    }

    static func account(_ response: CJ) throws -> (subject: String, namespace: String) {
        guard let subject = response["account_id"]?.stringValue,
              subject.wholeMatch(of: /dbid:[A-Za-z0-9_-]{1,128}/) != nil,
              let home = response["root_info"]?["home_namespace_id"]?.stringValue,
              home.wholeMatch(of: /[0-9]{1,32}/) != nil, response["disabled"] != .bool(true)
        else { throw ComponentAdapterError.denied }
        return (subject, home)
    }

    init(_ selector: String, subject: String) throws {
        let parts = selector.components(separatedBy: "/")
        guard parts.count == 3, parts[0] == subject,
              subject.wholeMatch(of: /dbid:[A-Za-z0-9_-]{1,128}/) != nil,
              parts[1].wholeMatch(of: /[0-9]{1,32}/) != nil, Self.validID(parts[2])
        else { throw ComponentAdapterError.denied }
        self.subject = subject
        namespace = parts[1]
        folder = parts[2]
    }

    func verify(_ response: CJ) throws {
        let me = try Self.account(response)
        guard me.subject == subject, me.namespace == namespace else { throw ComponentAdapterError.denied }
    }

    func chain(_ relative: String) throws -> [String] {
        let ids = relative.isEmpty ? [] : relative.components(separatedBy:"/")
        guard ids.count <= 5, ids.allSatisfy(Self.validID), !ids.contains(folder),
              Set(ids).count == ids.count else { throw ComponentAdapterError.denied }
        return ids
    }
}

enum EcoN09: Sendable {
    static let origin = "https://api.dropboxapi.com"
    static let metadata: Set<String> = ["account_info.read","files.metadata.read"]
    static let content: Set<String> = ["files.content.read"]
    static let write: Set<String> = ["files.content.write"]

    /// The signed OAuth service calls this only after token exchange.
    /// Dropbox's identity and revocation RPCs both take JSON null.
    static func identity(_ proof: OAuthProof) async throws -> String {
        guard metadata.isSubset(of:proof.scopes),
              proof.scopes.isSubset(of:metadata.union(content).union(write))
        else { throw ComponentAdapterError.denied }
        try await proof.check()
        let endpoint = try ServiceEndpoint(official:origin + "/2/users/get_current_account")
        let response = try await proof.transport.send(endpoint,url:endpoint.url(),method:"POST",
            headers:["Authorization":"Bearer " + proof.access,"Content-Type":"application/json"],
            body:Data("null".utf8),limit:65536,timeout:15,beforeWrite:proof.check)
        try await proof.check()
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response) else { throw ComponentAdapterError.invalid }
        let me = try DropboxRoot.account(ComponentJSONDocument.decode(response.body,path:"dropbox.identity",maxDepth:16))
        guard proof.response["account_id"] == nil || proof.response["account_id"] == .string(me.subject),
              proof.subject == "oauth" || proof.subject == me.subject else { throw ComponentAdapterError.denied }
        return me.subject
    }

    static func revoke(_ access: String, transport: ServiceTransport) async -> String {
        do {
            let endpoint = try ServiceEndpoint(official:origin + "/2/auth/token/revoke")
            let response = try await transport.send(endpoint,url:endpoint.url(),method:"POST",
                headers:["Authorization":"Bearer " + access,"Content-Type":"application/json"],
                body:Data("null".utf8),limit:16384,timeout:15)
            if response.status == 200 {
                let value = try JSONDecoder().decode(CJ.self,from:response.body)
                if value == .null || value == .object([:]) { return "accepted" }
            }
        } catch {}
        return "unconfirmed"
    }
}
