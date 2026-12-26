import AidesCore
import CryptoKit
import Foundation
import Security

/// Only the fixed Google token endpoint can supply an ID token. UserInfo
/// independently binds the access token to its stable subject on every grant.
enum EcosystemGoogleIdentity {
    static func verify(_ proof: OAuthProof, client: String) async throws -> String {
        guard proof.access.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ComponentAdapterError.denied }
        let subject: String
        if proof.response["id_token"] != nil {
            subject = try await signedSubject(proof,client:client)
        } else {
            // OIDC permits refresh responses to omit the ID token. The
            // coordinator has already authenticated the registration and
            // pinned the subject, client, connection and scope set.
            guard proof.subject != "oauth" else { throw ComponentAdapterError.denied }
            subject = proof.subject
        }
        guard subject != "oauth", proof.subject == "oauth" || subject == proof.subject else {
            throw ComponentAdapterError.denied
        }
        try await proof.check()
        let info = try await GmailAgentOAuth.identity(proof.access,transport:proof.transport,beforeWrite:proof.check)
        guard info["sub"] == .string(subject) else { throw ComponentAdapterError.denied }
        try await proof.check()
        return subject
    }

    private static func encoded(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of:"+",with:"-")
            .replacingOccurrences(of:"/",with:"_").replacingOccurrences(of:"=",with:"")
    }

    private static func decoded(_ text: String) throws -> Data {
        let base = text.replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
        guard !text.isEmpty, let bytes = Data(base64Encoded:base + String(repeating:"=",count:(4 - base.utf8.count % 4) % 4)),
              encoded(bytes) == text else { throw ComponentAdapterError.denied }
        return bytes
    }

    private static func signedSubject(_ proof: OAuthProof, client: String) async throws -> String {
        let now = Int(Date.now.timeIntervalSince1970)
        let denied = ComponentAdapterError.denied
        guard let token = proof.response["id_token"]?.stringValue, token.utf8.count <= 16_384 else { throw denied }
        let parts = token.components(separatedBy:".")
        guard parts.count == 3,
              let header = try? ComponentJSONDocument.decode(decoded(parts[0]),path:"header"),
              header["alg"] == .string("RS256"), header["crit"] == nil, header["b64"] == nil,
              let kid = header["kid"]?.stringValue, kid.wholeMatch(of:/[A-Za-z0-9_-]{1,256}/) != nil,
              let claims = try? ComponentJSONDocument.decode(decoded(parts[1]),path:"claims"),
              claims["iss"] == .string("https://accounts.google.com") || claims["iss"] == .string("accounts.google.com"),
              claims["aud"] == .string(client), claims["azp"] == nil || claims["azp"] == .string(client),
              let issued = claims["iat"]?.intValue, issued > 0, issued <= now,
              let expiry = claims["exp"]?.intValue, expiry > now,
              claims["nbf"] == nil || (claims["nbf"]?.intValue ?? Int.max) <= now,
              let subject = claims["sub"]?.stringValue, subject.wholeMatch(of:/[A-Za-z0-9_-]{1,255}/) != nil
        else { throw denied }
        if let hash = claims["at_hash"] {
            let digest = SHA256.hash(data:Data(proof.access.utf8))
            guard hash == .string(encoded(Data(digest.prefix(16)))) else { throw denied }
        }
        let signature = try decoded(parts[2])
        // Never take a key or a URL from the JWT. No bearer sent to JWKS.
        let keys = try ServiceEndpoint(official:"https://www.googleapis.com/oauth2/v3/certs")
        let response = try await proof.transport.send(keys,url:keys.url(),method:"GET",
            headers:["Accept":"application/json"],limit:128 << 10,beforeWrite:proof.check)
        try await proof.check()
        guard response.status == 200, OAuthStandardService.isJSON(response),
              let document = try? ComponentJSONDocument.decode(response.body,path:"jwks"), document["error"] == nil,
              let matches = document["keys"]?.arrayValue?.filter({ $0["kid"] == .string(kid) }), matches.count == 1,
              let key = matches.first, key["use"] == .string("sig"), key["kty"] == .string("RSA"),
              key["alg"] == .string("RS256"), key["e"] == .string("AQAB"),
              let n = key["n"]?.stringValue, let modulus = try? decoded(n),
              [256,384,512].contains(modulus.count), (modulus.first ?? 0) >= 128
        else { throw denied }
        // Security.framework accepts a PKCS #1 public key. Both lengths
        // always fit the two-octet DER form for the accepted modulus sizes.
        func length(_ count: Int) -> [UInt8] { [0x82,UInt8(count >> 8),UInt8(count & 255)] }
        let integer = Data([0x02] + length(modulus.count + 1) + [0]) + modulus
        let pair = integer + Data([0x02,0x03,0x01,0x00,0x01])
        let der = Data([0x30] + length(pair.count)) + pair
        let attributes = [kSecAttrKeyType:kSecAttrKeyTypeRSA,kSecAttrKeyClass:kSecAttrKeyClassPublic] as CFDictionary
        guard let publicKey = SecKeyCreateWithData(der as CFData,attributes,nil),
              SecKeyVerifySignature(publicKey,.rsaSignatureMessagePKCS1v15SHA256,
                Data((parts[0] + "." + parts[1]).utf8) as CFData,signature as CFData,nil)
        else { throw denied }
        return subject
    }
}
