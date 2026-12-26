import CryptoKit
import Foundation

/// Short-lived host-issued capabilities for a particular projection. These
/// references carry no authorization. They expire on restart or scope change.
struct CardReferences: Sendable {
    private static let key = SymmetricKey(size:.bits256)
    let scope: [String]

    private struct Payload: Codable {
        let name: String
        let checksum: String
        let revision: String?
        let expires: Int
    }

    func issue(_ kind:String, name:String, checksum:String, revision:String? = nil, now:Date = .now) throws -> String {
        let body = Payload(name:name,checksum:checksum,revision:revision,expires:Int(now.timeIntervalSince1970)+600)
        let auth = try JSONEncoder().encode(["CardDAV-v1",kind]+scope)
        guard let bytes = try AES.GCM.seal(JSONEncoder().encode(body),using:Self.key,authenticating:auth).combined else {
            throw ComponentAdapterError.invalid
        }
        let token = bytes.base64EncodedString()
        guard token.count <= (kind == "draft" ? 256 : 1024) else { throw ComponentAdapterError.limit }
        return token
    }

    func resolve(_ kind:String, token:String, now:Date = .now) throws -> (name:String,checksum:String,revision:String?) {
        let auth = try JSONEncoder().encode(["CardDAV-v1",kind]+scope)
        guard token.utf8.count <= 1024, let data = Data(base64Encoded:token), data.base64EncodedString() == token,
              let box = try? AES.GCM.SealedBox(combined:data),
              let decoded = try? AES.GCM.open(box,using:Self.key,authenticating:auth),
              let payload = try? JSONDecoder().decode(Payload.self,from:decoded),
              payload.expires > Int(now.timeIntervalSince1970) else { throw ComponentAdapterError.denied }
        return (payload.name,payload.checksum,payload.revision)
    }
}
