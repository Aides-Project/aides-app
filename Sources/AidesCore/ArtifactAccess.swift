import Foundation

/// Reading a previous answer doesn't authorize a new use of its data.
public enum ArtifactPurpose: String, Codable, Sendable {
    case display, copy, cite, export, saveAs, run, edit, model

    package var allowsClientDownload: Bool {
        switch self {
        case .display, .copy, .cite, .export, .saveAs, .edit: true
        case .run, .model: false
        }
    }
}

/// The bearer supplies the device. The host independently resolves scope and
/// verifies the immutable revision against the persisted owning message.
public struct ArtifactAccess: Codable, Equatable, Sendable {
    public let workspaceID: UUID
    public let areaID: UUID?
    public let chatID: UUID
    public let messageID: UUID
    public let reference: ArtifactRef
    public let purpose: ArtifactPurpose

    public init(workspaceID: UUID, areaID: UUID?, chatID: UUID, messageID: UUID,
                reference: ArtifactRef, purpose: ArtifactPurpose) {
        self.workspaceID = workspaceID
        self.areaID = areaID
        self.chatID = chatID
        self.messageID = messageID
        self.reference = reference
        self.purpose = purpose
    }

    package func owningMessage(in app: AppState) -> Message? {
        guard reference.revision > 0, let chat = app.chats.first(where: { $0.id == chatID }) else { return nil }
        if let project = chat.projectID {
            guard let current = app.projects.first(where: { $0.id == project }), current.areaID == areaID,
                  chat.areaID == nil || chat.areaID == areaID else { return nil }
        } else if chat.areaID != areaID { return nil }
        if let areaID, !app.areas.contains(where: { $0.id == areaID }) { return nil }
        guard let message = chat.messages.first(where: { $0.id == messageID }),
              message.role == .assistant, message.privateReplyExpiry == nil,
              message.presentation?.blocks.contains(where: { $0.artifact == reference }) == true else { return nil }
        return message
    }
}

/// Minimal wire metadata, never a host filename, path, URL, grant or blob key.
package struct ArtifactDescriptor: Codable, Sendable {
    package static let header = "X-Aides-Artifact"
    package let access: ArtifactAccess
    package let format: ArtifactFormat
    package let byteCount: Int
    package let sha256: String
    package let expiresAt: Date?

    package init(access: ArtifactAccess, format: ArtifactFormat, byteCount: Int, sha256: String, expiresAt: Date?) {
        self.access = access
        self.format = format
        self.byteCount = byteCount
        self.sha256 = sha256
        self.expiresAt = expiresAt
    }

    package func matches(_ request: ArtifactAccess, length: Int64, now: Date = .now) -> Bool {
        access == request && access.reference.revision > 0 && access.purpose.allowsClientDownload &&
        (1...format.maximumBytes).contains(byteCount) && length == Int64(byteCount) &&
        sha256.utf8.count == 64 && (expiresAt.map { $0 > now } ?? true)
    }

    package func verified(_ data: Data, for request: ArtifactAccess) -> ArtifactDownload? {
        guard matches(request, length: Int64(data.count)),
              ArtifactFormat.digest(data) == sha256, format.accepts(data),
              expiresAt.map({ $0 > .now }) ?? true else { return nil }
        return ArtifactDownload(descriptor: self, data: data)
    }
}

/// Intentionally not Codable. A download belongs to a live lease, not AppState.
public struct ArtifactDownload: Sendable {
    package let descriptor: ArtifactDescriptor
    public let data: Data
    public var access: ArtifactAccess { descriptor.access }
    public var format: ArtifactFormat { descriptor.format }
    public var byteCount: Int { descriptor.byteCount }
    public var sha256: String { descriptor.sha256 }
    public var expiresAt: Date? { descriptor.expiresAt }

    package init(descriptor: ArtifactDescriptor, data: Data) {
        self.descriptor = descriptor
        self.data = data
    }
}
