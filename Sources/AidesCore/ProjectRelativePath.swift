import Foundation

/// A project-scoped name, never a grant. In particular this does not change
/// the single-leaf contract used by component, attachment and legacy edit APIs.
package struct ProjectRelativePath: Codable, Hashable, Sendable {
    package let value: String
    package let components: [String]
    package var leaf: String { components[components.count - 1] }

    /// Only for duplicate detection. Never use the folded spelling for I/O.
    package var key: String { Self.fold(value) }

    package init(_ value: String) throws {
        guard !value.isEmpty, value.utf8.count <= 1_024 else { throw ChatAttachmentFileError.invalidPath }
        let parts = value.components(separatedBy: "/")
        guard parts.count <= 32 else { throw ChatAttachmentFileError.invalidPath }
        for part in parts {
            try ComponentFilePin.validate(part)
            let normalized = Self.fold(part.precomposedStringWithCompatibilityMapping)
            try ComponentFilePin.validate(normalized)
            guard !normalized.unicodeScalars.contains(where: { "∕⁄⧸⫽∖⧵⧹╱╲∶".unicodeScalars.contains($0) }),
                  !Self.protected.contains(normalized),
                  !normalized.hasPrefix("credentials."), !normalized.hasPrefix("secrets."),
                  !normalized.hasPrefix("service-account."), !normalized.hasSuffix(".keystore") else {
                throw ChatAttachmentFileError.invalidPath
            }
        }
        self.value = value
        self.components = parts
    }

    private static let protected: Set<String> = [
        "check.sh", "credentials", "passwords", "passwords.json", "token.json", "tokens.json",
        "client_secret.json", "private.key", "id_dsa", "id_xmss"
    ]

    private static func fold(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    package init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}
