import CryptoKit
import Foundation

/// A one-message approval of the complete input. This does not grant
/// a model, lookup, attachment, operation, document or follow-up.
package struct SharedSubagentInput: Codable, Equatable, Sendable {
    private let version: Int
    private let digest: Data

    package init(_ text: String) {
        version = 1
        digest = Data(SHA256.hash(data: Data(text.utf8)))
    }

    package func matches(_ text: String) -> Bool {
        self == Self(text) && !text.isEmpty && !text.utf8.contains(0)
    }
}
