import CryptoKit
import Foundation

/// Both ends can locate a lost receipt without matching message text or
/// exposing another device's submission key. A client cannot choose the
/// actual message ID or reuse a key to alias a different chat or sender.
package enum ChatSubmission {
    package static func messageID(device: UUID, chat: UUID, request: UUID) -> UUID {
        let key = "aides-chat-submission-v1/\(device.uuidString)/\(chat.uuidString)/\(request.uuidString)"
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
