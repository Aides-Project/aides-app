import AidesCore
import Foundation

/// Issued by trusted projections. Never decoded from a model or client request.
enum ArtifactSource: Codable, Equatable, Sendable {
    case generated
    case snapshot(attachmentID: UUID, replyID: UUID?)
    case component(installationID: UUID, bindingID: UUID, operationID: UUID)
    case operation(UUID)
    case document(documentID: UUID, version: Int)
}

/// The storage key is independent of both the public revision and the content
/// digest. Two simultaneous edits of the same revision never share a file.
struct ArtifactRecord: Codable, Equatable, Sendable {
    let blobID: UUID
    let ref: ArtifactRef
    let workspaceID: UUID
    let chatID: UUID
    let messageID: UUID
    let areaID: UUID?
    let projectID: UUID?
    let format: ArtifactFormat
    let byteCount: Int
    let sha256: String
    let createdAt: Date
    let source: ArtifactSource
    let expiresAt: Date?
    // Only on the original. Revoking a cover must not recycle an old
    // reference for a different export, even after a restart.
    var lastReportRevision: Int?
    // Only on derived versions. Persist no token, destination or input bytes.
    var reportReceipt: WeeklyReportReceipt?

    func checkLifetime() throws {
        if let expiresAt, !(expiresAt > .now) { throw ArtifactFileError.expired }
    }
}

enum ArtifactFileError: Error, Equatable {
    case invalid, unavailable, conflict, expired
}
