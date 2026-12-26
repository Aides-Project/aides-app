import Foundation

/// These are requests against a persisted message. The wire has no place for
/// client-supplied source, input, state, permission, device or runner options.
package struct CanvasSessionStart: Codable, Sendable {
    // A client can cancel startup before it receives the host-issued session ID.
    package let attemptID: UUID
    package let access: ArtifactAccess
    package let blockID: String
    package let presentationRevision: Int

    package init(access: ArtifactAccess, blockID: String, presentationRevision: Int, attemptID: UUID = UUID()) {
        self.attemptID = attemptID
        self.access = access
        self.blockID = blockID
        self.presentationRevision = presentationRevision
    }
}

package struct CanvasSessionEvent: Codable, Sendable {
    package let sessionID: UUID
    package let reference: ArtifactRef
    package let event: CanvasEvent

    package init(sessionID: UUID, reference: ArtifactRef, event: CanvasEvent) {
        self.sessionID = sessionID
        self.reference = reference
        self.event = event
    }
}

package struct CanvasSessionStop: Codable, Sendable {
    package let attemptID: UUID

    package init(attemptID: UUID) { self.attemptID = attemptID }
}

/// Bound the envelope separately from the raw frame so CanvasFrame.decode
/// applies the same depth, duplicate-key and byte limits on both ends.
package struct CanvasSessionReceipt: Codable, Sendable {
    package static let header = "X-Aides-Canvas"
    package let sessionID: UUID
    package let reference: ArtifactRef
    package let sequence: Int
    package let expiresAt: Date?

    package init(sessionID: UUID, reference: ArtifactRef, sequence: Int, expiresAt: Date?) {
        self.sessionID = sessionID
        self.reference = reference
        self.sequence = sequence
        self.expiresAt = expiresAt
    }
}
