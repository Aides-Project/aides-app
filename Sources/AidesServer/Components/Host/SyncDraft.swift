import AidesCore
import Foundation

/// The editor owns the draft. Neither side of this comparison is inserted
/// into a sync checkpoint, log, or a queue for automatic write retries.
struct SyncDraft: Sendable {
    let id: String
    let baseVersion: String
    let content: CJ

    struct Comparison: Sendable {
        let draft: CJ
        let remote: CJ?
        let version: String?
        let conflict: Bool

        /// A successful comparison still requires an authorized conditional
        /// write with this exact version at the provider.
        @discardableResult
        func requireUnchanged() throws -> String {
            guard !conflict, let version else { throw ComponentAdapterError.conflict }
            return version
        }

        /// DAV If-Match must carry a single strong validator, never a
        /// wildcard, a list or a weak tag even if it compares equal.
        func requireStrongETag() throws -> String {
            let tag = try requireUnchanged()
            guard WebDAVPreviewSupport.strong(tag) else { throw ComponentAdapterError.conflict }
            return tag
        }
    }

    /// The adapter must fetch by stable ID in the same authorized resource.
    /// Only a confirmed deletion is represented by (nil, nil).
    func compare(remote: CJ?, version: String?) throws -> Comparison {
        guard SyncCheckpoint.validID(id), Self.validVersion(baseVersion),
              version.map(Self.validVersion) != false, (remote == nil) == (version == nil),
              remote?["id"].map({ $0.stringValue?.utf8.elementsEqual(id.utf8) == true }) != false,
              remote != .null else { throw ComponentAdapterError.invalid }
        return Comparison(draft: content, remote: remote, version: version,
                          conflict: version?.utf8.elementsEqual(baseVersion.utf8) != true)
    }

    private static func validVersion(_ value: String) -> Bool {
        (1...4096).contains(value.utf8.count) &&
            !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}
