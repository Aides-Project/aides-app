import CryptoKit
import Foundation
import Security

public enum ChatGPTPlan {
    public static let resource = "https://api.openai.com/v1"
    private static let issuer = "https://auth.openai.com"
    private static let requiredScopes: Set<String> = ["offline_access", "resource.invoke", "chatgpt.tokens.use.direct"]

    public struct Tokens: Codable, Sendable {
        public let accessToken: String
        public let refreshToken: String
        public let idToken: String?
        public let expiresIn: Int
        public let scope: String
        public let tokenType: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token", refreshToken = "refresh_token", idToken = "id_token"
            case expiresIn = "expires_in", scope, tokenType = "token_type"
        }
    }

    public struct Identity: Decodable, Sendable {
        public let subject: String
        public let email: String?
        let issuer: String
        let audience: Audience
        let expiration: Double
        let nonce: String

        enum CodingKeys: String, CodingKey {
            case subject = "sub", email, issuer = "iss", audience = "aud", expiration = "exp", nonce
        }
    }

    struct Audience: Decodable {
        let values: [String]

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let audience = try? value.decode(String.self) {
                values = [audience]
            } else {
                values = try value.decode([String].self)
            }
        }

        func matches(_ clientID: String) -> Bool {
            values == [clientID]
        }
    }

    public struct CatalogModel: Decodable, Sendable {
        public let slug: String
        public let displayName: String
        let visibility: String

        // Estimated usable window on this account, not the model's native
        // maximum. An override ceiling alone never enables extra capacity.
        package let contextLength: Int?

        enum CodingKeys: String, CodingKey {
            case slug, displayName = "display_name", visibility
            case window = "context_window", maximum = "max_context_window"
            case percent = "effective_context_window_percent"
        }

        public init(from decoder: Decoder) throws {
            let row = try decoder.container(keyedBy: CodingKeys.self)
            slug = try row.decode(String.self, forKey: .slug)
            displayName = try row.decode(String.self, forKey: .displayName)
            visibility = try row.decode(String.self, forKey: .visibility)
            let window = (try? row.decode(Int.self, forKey: .window)) ?? 0
            let maximum = (try? row.decode(Int.self, forKey: .maximum)) ?? 0
            guard window > 0 || (1..<32_768).contains(maximum) else { contextLength = nil; return }
            // A malformed optional constraint must not enable expansion or
            // raise a smaller confirmed window. Keep the model selectable.
            var bound = min(window > 0 ? window : 32_768, 131_072)
            if row.contains(.maximum), try !row.decodeNil(forKey: .maximum) {
                bound = min(bound, maximum > 0 ? maximum : 32_768)
            }
            // Keep the existing allowance through 32K. Reserve ten percent
            // of growth for reasoning and estimation error, or the account's
            // larger reserve. Never deduct both margins.
            var usable = bound - max(0, bound - 32_768) / 10
            if row.contains(.percent), try !row.decodeNil(forKey: .percent) {
                let percent = (try? row.decode(Int.self, forKey: .percent)) ?? 0
                usable = min(usable, (1...100).contains(percent) ? bound * percent / 100 : 32_768)
            }
            contextLength = usable
        }
    }

    private struct Catalog: Decodable { let models: [CatalogModel] }
    private struct Header: Decodable { let alg: String; let kid: String }
    private struct KeySet: Decodable {
        struct Key: Decodable { let kty: String; let kid: String; let n: String?; let e: String? }
        let keys: [Key]
    }

    public static func authorizeURL(
        hostID: String, clientID: String?, redirect: String, state: String, nonce: String, verifier: String
    ) throws -> URL {
        guard var url = URLComponents(string: issuer + "/api/accounts/authorize") else {
            throw ModelExecutionError.invalidConfiguration
        }
        let challenge = encodeURL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let fields = [
            "client_id": clientID ?? "dynamic_agent_client",
            "response_type": "code", "redirect_uri": redirect,
            "scope": "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
            "ext_agent_host_id": hostID, "resource": resource, "state": state, "nonce": nonce,
            "code_challenge_method": "S256", "code_challenge": challenge
        ]
        url.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        if clientID == nil { url.queryItems?.append(URLQueryItem(name: "agent_name_hint", value: "Aides")) }
        guard let address = url.url else { throw ModelExecutionError.invalidConfiguration }
        return address
    }

    public static func exchangeCode(
        _ code: String, clientID: String, redirect: String, verifier: String
    ) async throws -> Tokens {
        try await tokens([
            "grant_type": "authorization_code", "code": code, "client_id": clientID,
            "redirect_uri": redirect, "code_verifier": verifier, "resource": resource
        ])
    }

    public static func refresh(_ refreshToken: String, clientID: String) async throws -> Tokens {
        try await tokens([
            "grant_type": "refresh_token", "refresh_token": refreshToken, "client_id": clientID, "resource": resource
        ])
    }

    public static func revoke(_ refreshToken: String, clientID: String) async throws {
        let response = try await ModelTransport.exchange(try form("/api/accounts/oauth/revoke", [
            "token": refreshToken, "token_type_hint": "refresh_token", "client_id": clientID
        ]))
        guard response.statusCode == 200 else { throw ModelExecutionError.unavailable }
    }

    public static func models(accessToken: String) async throws -> [CatalogModel] {
        var request = URLRequest(url: URL(string: resource + "/models")!)
        request.setValue("Bearer " + (try bearer(accessToken)), forHTTPHeaderField: "Authorization")
        let catalog = try ModelTransport.decode(Catalog.self, from: await ModelTransport.exchange(request))
        return catalog.models.filter { $0.visibility == "list" && (1...256).contains($0.slug.utf8.count) }
    }

    public static func verifyIdentity(_ token: String?, clientID: String, nonce: String) async throws -> Identity {
        try await verifyIdentity(token, clientID: clientID, nonce: nonce, exchange: ModelTransport.exchange)
    }

    static func verifyIdentity(
        _ token: String?, clientID: String, nonce: String, exchange: ModelClient.Exchange
    ) async throws -> Identity {
        guard let token, token.utf8.count <= 16_384 else { throw ModelExecutionError.unauthorized }
        let pieces = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let decoder = JSONDecoder()
        guard pieces.count == 3, let headerData = decodeURL(pieces[0]),
              let header = try? decoder.decode(Header.self, from: headerData), header.alg == "RS256",
              let claimsData = decodeURL(pieces[1]), let signature = decodeURL(pieces[2]),
              let identity = try? decoder.decode(Identity.self, from: claimsData),
              identity.issuer == issuer, identity.audience.matches(clientID), identity.nonce == nonce,
              identity.expiration > Date.now.timeIntervalSince1970, !identity.subject.isEmpty else {
            throw ModelExecutionError.unauthorized
        }
        let request = URLRequest(url: URL(string: issuer + "/.well-known/jwks.json")!)
        let keys = try ModelTransport.decode(KeySet.self, from: await exchange(request))
        guard let key = keys.keys.first(where: { $0.kid == header.kid && $0.kty == "RSA" }),
              let modulus = key.n.flatMap(decodeURL), let exponent = key.e.flatMap(decodeURL),
              !modulus.isEmpty, !exponent.isEmpty else { throw ModelExecutionError.unauthorized }
        let der = field(0x30, integer(modulus) + integer(exponent))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let publicKey = SecKeyCreateWithData(der as CFData, attributes, nil),
              SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data((pieces[0] + "." + pieces[1]).utf8) as CFData, signature as CFData, nil) else {
            throw ModelExecutionError.unauthorized
        }
        return identity
    }

    static func bearer(_ token: String) throws -> String {
        guard (1...16_384).contains(token.utf8.count), token.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw ModelExecutionError.unauthorized
        }
        return token
    }

    private static func tokens(_ fields: [String: String]) async throws -> Tokens {
        let request = try form("/api/accounts/oauth/token", fields)
        let payload = try await ModelTransport.exchange(request)
        if [400, 401, 403].contains(payload.statusCode) { throw ModelExecutionError.unauthorized }
        let result = try ModelTransport.decode(Tokens.self, from: payload)
        guard result.tokenType.lowercased() == "bearer", result.expiresIn > 0, !result.refreshToken.isEmpty,
              requiredScopes.isSubset(of: Set(result.scope.split(separator: " ").map(String.init))) else {
            throw ModelExecutionError.unauthorized
        }
        _ = try bearer(result.accessToken)
        return result
    }

    private static func form(_ path: String, _ fields: [String: String]) throws -> URLRequest {
        var components = URLComponents()
        components.queryItems = fields.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let query = components.percentEncodedQuery else { throw ModelExecutionError.invalidConfiguration }
        var request = URLRequest(url: URL(string: issuer + path)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(query.replacingOccurrences(of: "+", with: "%2B").utf8)
        return request
    }

    private static func encodeURL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func decodeURL(_ value: String) -> Data? {
        let base = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.utf8.count % 4) % 4))
    }

    private static func integer(_ contents: Data) -> Data {
        let magnitude = Data(contents.drop(while: { $0 == 0 }))
        let encoded = (magnitude.first ?? 0) >= 128 || magnitude.isEmpty ? Data([0]) + magnitude : magnitude
        return field(0x02, encoded)
    }

    private static func field(_ tag: UInt8, _ data: Data) -> Data {
        var count = data.count
        var octets: [UInt8] = []
        repeat {
            octets.insert(UInt8(count & 0xff), at: 0)
            count >>= 8
        } while count > 0
        let length = data.count < 128 ? octets : [0x80 | UInt8(octets.count)] + octets
        return Data([tag] + length) + data
    }
}
