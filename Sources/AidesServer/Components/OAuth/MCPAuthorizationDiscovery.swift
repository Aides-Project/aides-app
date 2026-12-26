import AidesCore
import Foundation

extension MCPAuthorization {
    private struct Discovery {
        let transport: ServiceTransport
        let review: MCPAuthorization
        let check: @Sendable () async throws -> Void

        /// A missing document may have an alternate standardized location.
        /// Bad metadata, redirects, authorization failures and outages cannot
        /// trigger a fallback to a different document or registration method.
        func fetch(_ addresses: [String], publicClient: Bool = false, body: CJ? = nil) async throws -> CJ {
            for address in addresses {
                try Task.checkCancellation()
                try await check()
                let endpoint = try publicClient ? MCPAuthorization.official(address) : review.discoveryEndpoint(address)
                var headers = ["Accept":"application/json"]
                if body != nil { headers["Content-Type"] = "application/json" }
                let response = try await transport.send(endpoint,url:endpoint.url(),
                    method:body == nil ? "GET" : "POST",headers:headers,
                    body:body.map { try JSONEncoder().encode($0) },limit:65_536,timeout:10,beforeWrite:check)
                try await check()
                if body == nil, response.status == 404 { continue }
                if response.status == 429 || response.status >= 500 { throw ComponentAdapterError.unavailable }
                guard response.status == (body == nil ? 200 : 201), OAuthStandardService.isJSON(response),
                      let document = try? ComponentJSONDocument.decode(response.body,path:"mcpMetadata",maxDepth:12),
                      document.objectValue != nil, document["error"] == nil
                else { throw ComponentAdapterError.denied }
                return document
            }
            throw ComponentAdapterError.unavailable
        }
    }

    /// RFC 9728, then RFC 8414 and OIDC. Derive these exclusively from host
    /// pins, never from values in a remote document or a package.
    func metadataURLs(protectedResource: Bool) throws -> [String] {
        let address = protectedResource ? resource : issuer
        let root = "https://" + (try endpoint(address)).authority
        let path = String(address.dropFirst(root.count))
        let prefix = root + "/.well-known/"
        if protectedResource {
            let base = prefix + "oauth-protected-resource"
            return path.isEmpty ? [base] : [base + path,base]
        }
        let oauth = prefix + "oauth-authorization-server" + path
        let oidc = prefix + "openid-configuration" + path
        return path.isEmpty ? [oauth,oidc] : [oauth,oidc,address + "/.well-known/openid-configuration"]
    }

    private static func supports(_ document: CJ, _ key: String, _ values: Set<String>, optional: Bool = false) -> Bool {
        if document[key] == nil { return optional }
        guard let list = try? document.packageArray(key,"mcpMetadata"), Set(list).count == list.count else { return false }
        return values.isSubset(of:list)
    }

    func register(_ callback: String, _ transport: ServiceTransport, _ requested: Set<String>,
                  check: @escaping @Sendable () async throws -> Void) async throws -> String {
        let path = "/oauth/" + id
        guard let port = URLComponents(string:callback)?.port, (1024...65535).contains(port),
              callback == "http://127.0.0.1:\(port)" + path, !requested.isEmpty,
              requested.isSubset(of:scopes.values)
        else { throw ComponentAdapterError.denied }
        let discovery = Discovery(transport:transport,review:self,check:check)
        let protected = try await discovery.fetch(metadataURLs(protectedResource:true))
        guard protected["resource"] == .string(resource),
              Self.supports(protected,"authorization_servers",[issuer]),
              Self.supports(protected,"bearer_methods_supported",["header"],optional:true),
              Self.supports(protected,"scopes_supported",requested,optional:true)
        else { throw ComponentAdapterError.denied }
        let server = try await discovery.fetch(metadataURLs(protectedResource:false))
        guard server["issuer"] == .string(issuer), server["authorization_endpoint"] == .string(authorize),
              server["token_endpoint"] == .string(token),
              revoke == nil || server["revocation_endpoint"] == revoke.map(CJ.string),
              server["authorization_response_iss_parameter_supported"] != .bool(false),
              server["require_pushed_authorization_requests"] != .bool(true),
              Self.supports(server,"response_types_supported",["code"]),
              Self.supports(server,"code_challenge_methods_supported",["S256"]),
              Self.supports(server,"token_endpoint_auth_methods_supported",["none"],optional:true),
              Self.supports(server,"grant_types_supported",["authorization_code"],optional:true),
              Self.supports(server,"scopes_supported",requested,optional:true)
        else { throw ComponentAdapterError.denied }

        switch client {
        case .registered(let identifier):
            return identifier
        case .metadata(let address):
            guard server["client_id_metadata_document_supported"] == .bool(true)
            else { throw ComponentAdapterError.unavailable }
            let document = try await discovery.fetch([address],publicClient:true)
            guard document["client_id"] == .string(address), document["client_name"] == .string("Aides"),
                  document["token_endpoint_auth_method"] == .string("none"), document["client_secret"] == nil,
                  document["redirect_uris"] == .array([.string("http://127.0.0.1" + path)]),
                  Self.supports(document,"grant_types",["authorization_code"],optional:true),
                  Self.supports(document,"response_types",["code"],optional:true)
            else { throw ComponentAdapterError.denied }
            return address
        case .dynamic(let address):
            guard server["registration_endpoint"] == .string(address)
            else { throw ComponentAdapterError.denied }
            let registration: [String:CJ] = [
                "client_name":.string("Aides"),"token_endpoint_auth_method":.string("none"),
                "redirect_uris":.array([.string(callback)]),"response_types":.array([.string("code")]),
                "grant_types":.array([.string("authorization_code"),.string("refresh_token")]),
                "scope":.string(requested.sorted().joined(separator:" "))
            ]
            let reply = try await discovery.fetch([address],body:.object(registration))
            guard registration.allSatisfy({ reply[$0.key] == $0.value }),
                  reply["client_secret"] == nil, reply["client_secret_expires_at"] == nil,
                  reply["dpop_bound_access_tokens"] == nil || reply["dpop_bound_access_tokens"] == .bool(false),
                  let identifier = reply["client_id"]?.stringValue, !identifier.contains("://")
            else { throw ComponentAdapterError.denied }
            try HostAccount.validate(identifier,limit:1024)
            return identifier
        }
    }

    /// A challenge may request a new user decision. It never authorizes a
    /// retry, adds a scope or redirects discovery to an unreviewed address.
    func validateChallenge(_ header: String, allowed: Set<String>) throws {
        guard header.utf8.count <= 4096, header.prefix(7).lowercased() == "bearer ",
              header.utf8.allSatisfy({ (32...126).contains($0) }) else { throw ComponentAdapterError.denied }
        var input = header.dropFirst(7)
        var fields: [String:String] = [:]
        repeat {
            guard let match = input.prefixMatch(of:#/ *([a-zA-Z_][a-zA-Z0-9_-]*) *= *"([^"\\]*)" */#),
                  fields.updateValue(String(match.2),forKey:match.1.lowercased()) == nil
            else { throw ComponentAdapterError.denied }
            input = input[match.range.upperBound...]
            if input.isEmpty { break }
            guard input.removeFirst() == ",", !input.isEmpty else { throw ComponentAdapterError.denied }
        } while true
        if let url = fields["resource_metadata"], try !metadataURLs(protectedResource:true).contains(url) {
            throw ComponentAdapterError.denied
        }
        if let text = fields["scope"] {
            let challenge = try Self.parseScopes(text)
            guard challenge.isSubset(of:scopes.values), challenge.isSubset(of:allowed)
            else { throw ComponentAdapterError.denied }
        }
    }
}
