import Foundation

/// The owner of a completed answer, reconstructed by the host on read.
/// A correlation key never carries a permission, path or approval ticket.
package struct ChatTurnIdentity: Codable, Hashable, Sendable {
    package let workspaceID: UUID
    package let areaID: UUID?
    package let projectID: UUID?
    package let chatID: UUID
    package let originMessageID: UUID
    package let taskID: UUID
    package let attemptID: UUID

    package init(workspaceID: UUID, areaID: UUID?, projectID: UUID?, chatID: UUID,
                 originMessageID: UUID, taskID: UUID, attemptID: UUID) {
        self.workspaceID = workspaceID
        self.areaID = areaID
        self.projectID = projectID
        self.chatID = chatID
        self.originMessageID = originMessageID
        self.taskID = taskID
        self.attemptID = attemptID
    }
}

/// R1 on a second attempt can denote an entirely different passage. The
/// location (including its version) stays in host memory, off the wire.
package struct ChatSourceIdentity: Hashable, Sendable {
    package let turn: ChatTurnIdentity
    package let key: String
    package let location: SourceLocation

    package init(turn: ChatTurnIdentity, key: String, location: SourceLocation) {
        self.turn = turn
        self.key = key
        self.location = location
    }
}

/// Only created from the authenticated progress stream. There is no way to
/// decode a receipt from a model block, message payload or plain-text result.
package struct ChatResultIdentity: Hashable, Sendable {
    package let turn: ChatTurnIdentity
    package let sequence: Int

    package init?(_ event: TaskProgress, turn: ChatTurnIdentity) {
        guard event.workspaceID == turn.workspaceID, event.taskID == turn.taskID,
              event.chatID == turn.chatID, event.originMessageID == turn.originMessageID,
              event.attemptID == turn.attemptID, event.sequence > 0 else { return nil }
        self.turn = turn
        sequence = event.sequence
    }

    package func matches(_ plan: OperationPlan) -> Bool {
        plan.workspaceID == turn.workspaceID && plan.taskID == turn.taskID &&
            plan.chatID == turn.chatID && plan.originMessageID == turn.originMessageID &&
            plan.attemptID == turn.attemptID && plan.sequence == sequence
    }
}
