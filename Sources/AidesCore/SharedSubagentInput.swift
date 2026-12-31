import CryptoKit
import Foundation

/// A one-message approval of the complete input. This does not grant
/// a model, lookup, attachment, operation, document or follow-up.
package struct SharedSubagentInput: Codable, Equatable, Sendable {
    private let version: Int
    private let digest: Data

    /// The review of a continuing task covers additional calls by the
    /// selected model. Changing just the version of a v1 ticket must not
    /// confer this approval. Keep the original encoding and digest for v1.
    package init(_ text: String, continuing: Bool = false) {
        version = continuing ? 2 : 1
        var bytes = Data()
        if continuing { bytes.append(contentsOf: "aides/shared-subagent/2\0".utf8) }
        bytes.append(contentsOf: text.utf8)
        digest = Data(SHA256.hash(data: bytes))
    }

    package var continuing: Bool { version == 2 }
    package var isKnownFormat: Bool { (version == 1 || continuing) && digest.count == 32 }

    package func matches(_ text: String) -> Bool {
        isKnownFormat && !text.isEmpty && !text.utf8.contains(0) &&
            self == Self(text, continuing: continuing)
    }
}
