import AidesCore
import CryptoKit
import Foundation
import Synchronization

/// Only the pure field-free classification is reusable within one attempt.
/// The digest covers the exact UTF-8 bytes, never a message ID or a revision.
/// Authorizations, roles, identity, visibility and dependencies are checked
/// from the live snapshot even on a hit. Never retain bodies or rejections.
final class HistoryClassification: Sendable {
    @TaskLocal static var current: HistoryClassification?
    private let checked = Mutex(Set<SHA256.Digest>())

    // Check user restrictions before an old user/assistant pair becomes a
    // source. A direct answer with no planner does not grant access to a
    // future planning turn. Never treat an assistant quote as a directive.
    private let shareable = Mutex(Set<SHA256.Digest>())

    static func mayReuseUserInput(_ text: String) -> Bool {
        let key = SHA256.hash(data: Data(text.utf8))
        if current?.shareable.withLock({ $0.contains(key) }) == true { return true }
        guard !CloudDeliveryRestriction.applies(to:text), !ModelInputAudience.isRestricted(text) else { return false }
        current?.shareable.withLock { if $0.count < 2048 { $0.insert(key) } }
        return true
    }

    static func level(_ text: String) -> ModelContent.Level {
        guard let current else { return CloudBoundary.classify(text) }
        let key = SHA256.hash(data: Data(text.utf8))
        if current.checked.withLock({ $0.contains(key) }) { return .ordinary }
        let level = CloudBoundary.classify(text)
        if level == .ordinary {
            current.checked.withLock { if $0.count < 2048 { $0.insert(key) } }
        }
        return level
    }
}
