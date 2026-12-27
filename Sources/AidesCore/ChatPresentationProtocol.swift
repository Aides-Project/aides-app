import Foundation

/// Negotiated for each response. Never infer display capabilities from a
/// component ABI, device profile, earlier request or application release.
package enum ChatPresentationProtocol {
    package static let header = "X-Aides-Message-Presentation"
    package static let version = "1"

    /// Additive to presentation v1. This is a read-only correlation feature.
    /// In particular it cannot enable or authorize project editing.
    package static let turnHeader = "X-Aides-Chat-Turn"
    package static let turnVersion = "1"
}

extension CodingUserInfoKey {
    package static let negotiatedChatTurn = CodingUserInfoKey(rawValue: "aides.negotiatedChatTurn")!

    /// A pre-negotiation host can include temporary answers from a different
    /// device. Only the durable fallback is safe to consume in that case.
    package static let legacyChatProjection = CodingUserInfoKey(rawValue: "aides.legacyChatProjection")!
}
