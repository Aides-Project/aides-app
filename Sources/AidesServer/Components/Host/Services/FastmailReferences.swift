import AidesCore
import CryptoKit
import Foundation

/// Only references issued by this server instance may be used. Reload after
/// restart. Even a genuine reference does not confer permission to access it.
struct FastmailReferences: Sendable {
    private static let master = SymmetricKey(size: .bits256)
    private let key: SymmetricKey
    private var agent = false

    init(_ session: ServiceSession) throws {
        let account = try session.principal()
        let binding = session.request.binding
        guard let generation = binding.generation else { throw ComponentAdapterError.denied }
        let agent = session.request.caller == "agent"
        let purpose = agent ? ["agent",try TaskBasis.fingerprint(session.request.mailBasis)] : []
        try self.init(scope: purpose + [account.workspace.uuidString, account.installation.uuidString,
            account.owner.uuidString, binding.area.uuidString, binding.id.uuidString, generation.uuidString,
            account.origin, account.subject, account.id.uuidString, account.generation.uuidString])
        self.agent = agent
    }

    init(scope: [String]) throws {
        let context = try JSONEncoder().encode(["Fastmail v1"] + scope)
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial: Self.master, info: context, outputByteCount: 32)
    }

    private func message(_ kind: String, _ value: String) throws -> Data {
        guard (1...2048).contains(value.utf8.count) else { throw ComponentAdapterError.invalid }
        return try JSONEncoder().encode([kind, value])
    }

    func issue(_ kind: String, _ value: String) throws -> String {
        if agent {
            guard (1...2048).contains(value.utf8.count),
                  let bytes = try AES.GCM.seal(Data(value.utf8),using:key,authenticating:Data(kind.utf8)).combined
            else { throw ComponentAdapterError.invalid }
            return bytes.base64EncodedString()
        }
        let tag = HMAC<SHA256>.authenticationCode(for: try message(kind, value), using: key)
        return (Data(tag) + Data(value.utf8)).base64EncodedString()
    }

    func resolve(_ kind: String, _ reference: String) throws -> String {
        if agent {
            guard reference.utf8.count <= 3000, let data = Data(base64Encoded:reference),
                  let box = try? AES.GCM.SealedBox(combined:data),
                  let bytes = try? AES.GCM.open(box,using:key,authenticating:Data(kind.utf8)),
                  let value = String(data:bytes,encoding:.utf8) else { throw ComponentAdapterError.denied }
            return value
        }
        guard reference.utf8.count <= 3000, let data = Data(base64Encoded: reference), data.count > 32,
              data.base64EncodedString() == reference, let value = String(data: data.dropFirst(32), encoding: .utf8),
              HMAC<SHA256>.isValidAuthenticationCode(data.prefix(32), authenticating: try message(kind, value), using: key)
        else { throw ComponentAdapterError.denied }
        return value
    }

    // RFC 8621 Email content is immutable. Only these two maps can be
    // modified in place. Do not expire every row upon unrelated new mail.
    func version(_ item: CJ) throws -> String {
        guard let id = item["id"]?.stringValue, let thread = item["threadId"]?.stringValue,
              let keywords = item["keywords"]?.objectValue, let boxes = item["mailboxIds"]?.objectValue,
              !boxes.isEmpty, (Array(keywords.values) + boxes.values).allSatisfy({ $0 == .bool(true) })
        else { throw ComponentAdapterError.invalid }
        let content = try JSONEncoder().encode([["version", id, thread], keywords.keys.sorted(), boxes.keys.sorted()])
        return Data(HMAC<SHA256>.authenticationCode(for: content, using: key)).base64EncodedString()
    }
}
