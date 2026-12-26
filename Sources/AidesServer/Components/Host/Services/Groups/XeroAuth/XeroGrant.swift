import AidesCore
import Foundation

/// Only for the direct, TLS-protected token response. A decoded JWT is never
/// accepted as proof of identity. Xero must authenticate this same bearer on
/// both UserInfo and Connections before the workspace can publish a grant.
enum XeroGrant {
    static let issuer = "https://identity.xero.com"

    static func check(_ reply: CJ, client: String, requested: Set<String>) throws {
        guard reply["error"] == nil, reply["token_type"]?.stringValue?.lowercased() == "bearer",
              let duration = reply["expires_in"]?.intValue, (1...1800).contains(duration),
              let access = reply["access_token"]?.stringValue, access.utf8.count <= 32768,
              let refresh = reply["refresh_token"]?.stringValue, access != refresh,
              refresh.wholeMatch(of:#/[A-Za-z0-9._~+/-]{1,32768}={0,2}/#) != nil,
              reply["iss"] == nil || reply["iss"] == .string(issuer),
              reply["client_id"] == nil || reply["client_id"] == .string(client)
        else { throw ComponentAdapterError.denied }
        if let scope = reply["scope"] {
            guard let names = scope.stringValue?.components(separatedBy:" "),
                  names.count == requested.count, Set(names) == requested
            else { throw ComponentAdapterError.denied }
        }
        // Some token replies omit the redundant top-level scope field. Always
        // check the documented access token scope array, even if both exist.
        let claims = try claims(access)
        let now = Int(Date.now.timeIntervalSince1970)
        guard claims["iss"] == .string(issuer), claims["client_id"] == .string(client),
              claims["aud"] == .string(issuer + "/resources") || claims["aud"] == .string(client),
              let scopes = claims["scope"]?.arrayValue, scopes.count == requested.count,
              Set(scopes.compactMap(\.stringValue)) == requested,
              let subject = claims["sub"]?.stringValue, subject.wholeMatch(of:/[a-f0-9]{32}/) != nil,
              let expiration = claims["exp"]?.intValue, expiration > now, expiration <= now + 1860,
              expiration >= now + duration - 60,
              let start = claims["nbf"]?.intValue, start <= now + 60, start < expiration
        else { throw ComponentAdapterError.denied }
    }

    private static func claims(_ access: String) throws -> CJ {
        let parts = access.components(separatedBy:".")
        guard parts.count == 3, parts.allSatisfy({ $0.wholeMatch(of:/[a-zA-Z0-9_-]+/) != nil })
        else { throw ComponentAdapterError.denied }
        let base = parts[1].replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        let padded = base + String(repeating:"=",count:(4 - base.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded:padded), data.base64EncodedString() == padded,
              let value = try? ComponentJSONDocument.decode(data,path:"access",maxDepth:8,unsignedNumberKeys:["exp","nbf"])
        else { throw ComponentAdapterError.denied }
        return value
    }

    private static func get(_ path: String, proof: OAuthProof, limit: Int) async throws -> CJ {
        try await proof.check()
        let endpoint = try ServiceEndpoint(official:path)
        let response = try await proof.transport.send(endpoint,url:endpoint.url(),method:"GET",
            headers:["Authorization":"Bearer " + proof.access,"Accept":"application/json"],
            limit:limit,timeout:15,beforeWrite:proof.check)
        try await proof.check()
        if response.status == 401 || response.status == 403 { throw ComponentAdapterError.denied }
        guard response.status == 200 else { throw ComponentAdapterError.unavailable }
        // ComponentJSONDocument only accepts an object at the root. Wrap
        // both response types and reject attempts to inject sibling keys.
        let data = Data(#"{"result":"#.utf8) + response.body + Data("}".utf8)
        guard OAuthStandardService.isJSON(response),
              let wrapper = try? ComponentJSONDocument.decode(data,path:"xero",maxDepth:8),
              wrapper.objectValue?.count == 1, let document = wrapper["result"],
              document["error"] == nil, document["errors"] == nil
        else { throw ComponentAdapterError.denied }
        return document
    }

    static func identity(_ proof: OAuthProof) async throws -> String {
        let identity = try await get(issuer + "/connect/userinfo",proof:proof,limit:16 << 10)
        guard let user = identity["sub"]?.stringValue, user.wholeMatch(of:/[a-f0-9]{32}/) != nil,
              try claims(proof.access)["sub"] == .string(user),
              proof.subject == "oauth" || proof.subject == user
        else { throw ComponentAdapterError.denied }
        // No account-level default tenant. The business adapter requires a
        // fresh connection check for the explicit resource on each operation.
        let connections = try await get(XeroAppLink.origin + "/connections",proof:proof,limit:512 << 10)
        try requireOrganisation(connections)
        try await proof.check()
        return user
    }

    static func requireOrganisation(_ connections: CJ) throws {
        guard let rows = connections.arrayValue, (1...100).contains(rows.count)
        else { throw ComponentAdapterError.denied }
        var ids = Set<UUID>(), tenants = Set<UUID>(), hasOrganisation = false
        for row in rows {
            guard let id = row["id"]?.stringValue.flatMap(UUID.init(uuidString:)),
                  let tenant = row["tenantId"]?.stringValue.flatMap(UUID.init(uuidString:)),
                  ids.insert(id).inserted, tenants.insert(tenant).inserted,
                  let type = row["tenantType"]?.stringValue,
                  ["ORGANISATION","PRACTICE","PRACTICEMANAGER"].contains(type)
            else { throw ComponentAdapterError.denied }
            if type == "ORGANISATION" { hasOrganisation = true }
        }
        guard hasOrganisation else { throw ComponentAdapterError.denied }
    }
}
