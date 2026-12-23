import Foundation

/// Only tickets from the native picker are accepted. The host determines the
/// versions, byte count, participants and the precise scope of each approval.
package struct FileCopyPlan: Codable, Equatable, Sendable {
    package static let maximumBytes = 192 << 10

    package let source, target: FileLocationReference
    package let item: String
    package let folder: String?
    package let name: String

    package init(source: FileLocationReference, item: String, target: FileLocationReference,
                 folder: String? = nil, name: String) {
        self.source = source
        self.item = item
        self.target = target
        self.folder = folder
        self.name = name
    }

    package static func supports(_ item: FileLocationItem) -> Bool {
        item.kind == "file" && item.actions.contains(.read) &&
            (0...maximumBytes).contains(item.size ?? -1) && !item.version.isEmpty
    }

    /// The OneDrive upload session needs at least one byte. Reading an
    /// empty file for another destination remains an independent decision.
    package static func accepts(bytes: Int, at provider: FileLocationProvider) -> Bool {
        (0...maximumBytes).contains(bytes) && (provider != .onedrive || bytes > 0)
    }

    package var valid: Bool {
        source.workspace == target.workspace && source.area == target.area && source.project == target.project &&
            item.utf8.count == 64 && (folder == nil || folder?.utf8.count == 64) &&
            (1...255).contains(name.utf8.count) && name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !name.unicodeScalars.contains(where: { $0.properties.isBidiControl }) &&
            (try? ComponentFilePin.validate(name)) != nil
    }
}

package struct FileCopyReview: Codable, Equatable, Sendable {
    package let source, target: FileLocation
    package let origin: UUID
    package let host: UUID?
    package let original, destination, name: String
    package let bytes: Int
    package let approval: String

    package init(source: FileLocation, target: FileLocation, origin: UUID, host: UUID?,
                 original: String, destination: String, name: String, bytes: Int, approval: String) {
        self.source = source
        self.target = target
        self.origin = origin
        self.host = host
        self.original = original
        self.destination = destination
        self.name = name
        self.bytes = bytes
        self.approval = approval
    }
}

package enum FileCopyStatus: String, Codable, Sendable {
    case waiting, reading, writing, verified, cancelled, conflict, expired, denied
    case offline, locked, unavailable, limit, busy, timeout, failed, partial, unknown

    package var running: Bool { self == .reading || self == .writing }
}

/// Approval is always for a host-minted pending plan. A retry can only
/// consult that receipt. No action can include replacement arguments.
package enum FileCopyRequest: Codable, Equatable, Sendable {
    case prepare(FileCopyPlan)
    case approve(workspace: UUID, id: UUID, approval: String)
    case cancel(workspace: UUID, id: UUID)
    case status(workspace: UUID, id: UUID)
    case pending(workspace: UUID, area: UUID, project: UUID?)
}

package struct FileCopyReply: Codable, Equatable, Sendable {
    package let id: UUID?
    package let status: FileCopyStatus
    package let review: FileCopyReview?
    package let pending: [UUID]
    package let recent: [UUID]

    package init(_ status: FileCopyStatus, id: UUID? = nil, review: FileCopyReview? = nil, pending: [UUID] = [], recent: [UUID] = []) {
        self.status = status
        self.id = id
        self.review = review
        self.pending = pending
        self.recent = recent
    }
}
