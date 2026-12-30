import Foundation

extension TaskProgress {
    // A resumed item has no worker yet. Its old attempt still owns the
    // checkpoint and approval, but not new user submissions.
    package func matchesFollowUpTarget(_ target: UUID?) -> Bool {
        if status == .queued && phase == .resumed { return attemptID == nil && target != nil }
        return attemptID == target
    }
}

package enum ChatFollowUpMode: String, Sendable, Codable, CaseIterable {
    case queue, steer
}

package enum ChatFollowUpStatus: String, Sendable, Codable {
    case queued, received, applied, unapplied, withdrawn, started
}

/// The host derives both the submitting device and the public message ID.
/// Approval covers only this submission to the reviewed model.
package struct ChatFollowUpRequest: Codable, Sendable, Equatable {
    package var inputPolicyVersion: Int? = AppState.currentInputPolicy
    package let workspaceID: UUID
    package let chatID: UUID
    package let taskID: UUID
    package let originMessageID: UUID
    package let attemptID: UUID?
    package let requestID: UUID
    package let mode: ChatFollowUpMode
    package let text: String
    package let expectedRoute: ChatModelRoute
    package let approveCloud: Bool
    package let cloudPreferenceRevision: Int?
    /// As for a new message, a queued edit must match the policy the sender saw.
    package let expectedApproval: UUID?
    package var homeTask: HomeTaskContinuation?

    package init(workspaceID: UUID, chatID: UUID, taskID: UUID, originMessageID: UUID,
                 attemptID: UUID?, requestID: UUID, mode: ChatFollowUpMode, text: String,
                 expectedRoute: ChatModelRoute, approveCloud: Bool, cloudPreferenceRevision: Int? = nil,
                 expectedApproval: UUID? = nil) {
        self.workspaceID = workspaceID
        self.chatID = chatID
        self.taskID = taskID
        self.originMessageID = originMessageID
        self.attemptID = attemptID
        self.requestID = requestID
        self.mode = mode
        self.text = text
        self.expectedRoute = expectedRoute
        self.approveCloud = approveCloud
        self.cloudPreferenceRevision = cloudPreferenceRevision
        self.expectedApproval = expectedApproval
    }
}

package struct ChatFollowUpWithdrawal: Codable, Sendable, Equatable {
    package let workspaceID: UUID
    package let chatID: UUID
    package let taskID: UUID
    package let id: UUID
    package let queuedTaskID: UUID

    package init(workspaceID: UUID, chatID: UUID, taskID: UUID, id: UUID, queuedTaskID: UUID) {
        self.workspaceID = workspaceID
        self.chatID = chatID
        self.taskID = taskID
        self.id = id
        self.queuedTaskID = queuedTaskID
    }
}

/// Client display only. Bodies are included on the authorized chat snapshot,
/// never in task summaries, progress events, or the synchronization journal.
package struct ChatFollowUp: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package let chatID: UUID
    package let taskID: UUID
    package let originMessageID: UUID
    package let attemptID: UUID?
    package let mode: ChatFollowUpMode
    package let text: String
    package let sequence: Int
    package var status: ChatFollowUpStatus
    package let queuedTaskID: UUID?
    package var progress: TaskProgress?
    package var answer: String?
    package var continued: Bool?
    /// Set by the host only when the main request has changed.
    package var replacesDraft: Bool?

    package init(id: UUID, chatID: UUID, taskID: UUID, originMessageID: UUID, attemptID: UUID?,
                 mode: ChatFollowUpMode, text: String, sequence: Int,
                 status: ChatFollowUpStatus, queuedTaskID: UUID?) {
        self.id = id
        self.chatID = chatID
        self.taskID = taskID
        self.originMessageID = originMessageID
        self.attemptID = attemptID
        self.mode = mode
        self.text = text
        self.sequence = sequence
        self.status = status
        self.queuedTaskID = queuedTaskID
    }
}
