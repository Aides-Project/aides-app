import Foundation

/// Explicit, authenticated save-as only. The requester cannot choose a
/// project path or ask for another revision of the underlying file.
package struct ProjectEditOriginalRequest: Codable, Equatable, Sendable {
    package let revision: Int
    package let file, binding, target: UUID

    package init(revision: Int, file: UUID, binding: UUID, target: UUID) {
        self.revision = revision
        self.file = file
        self.binding = binding
        self.target = target
    }

    private struct Key: CodingKey {
        let stringValue: String
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { return nil }
    }

    package init(from decoder: Decoder) throws {
        let keys = try decoder.container(keyedBy: Key.self)
        guard Set(keys.allKeys.map(\.stringValue)) == ["revision", "file", "binding", "target"] else {
            throw StorageError("Unexpected original file parameter.")
        }
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        revision = try fields.decode(Int.self, forKey: .revision)
        file = try fields.decode(UUID.self, forKey: .file)
        binding = try fields.decode(UUID.self, forKey: .binding)
        target = try fields.decode(UUID.self, forKey: .target)
        guard revision > 0 else { throw StorageError("Invalid revision.") }
    }
}

package struct ProjectEditOriginal: Codable, Sendable {
    package let request: ProjectEditOriginalRequest
    package let run: UUID
    package let expires: Date
    package let digest: String
    package let bytes: Data

    package init(request: ProjectEditOriginalRequest, run: UUID, expires: Date, digest: String, bytes: Data) {
        self.request = request
        self.run = run
        self.expires = expires
        self.digest = digest
        self.bytes = bytes
    }

    package func matches(_ expected: ProjectEditOriginalRequest, run: UUID, now: Date = .now) -> Bool {
        self.request == expected && self.run == run && expires > now &&
            bytes.count <= ProjectEditBudget.hardFileBytes && LocalImport.digest(bytes) == digest &&
            String(validating: bytes, as: UTF8.self) != nil &&
            !bytes.contains(where: { $0 < 32 && ![9, 10, 12, 13].contains($0) })
    }
}
