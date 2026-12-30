import AidesCore
import Foundation

extension RunFollowUp {
    /// A previously displayed ledger receipt can survive a restore. Nothing
    /// in the prompt can turn an ordinary .steer into one of these records.
    var hostProgressOnly: Bool {
        guard display.mode == .steer, display.status == .applied,
              display.answer != nil, display.continued == nil, display.replacesDraft != true,
              let progress = display.progress, progress.taskID == display.taskID,
              progress.chatID == display.chatID, progress.originMessageID == display.originMessageID,
              progress.matchesFollowUpTarget(display.attemptID) else { return false }
        return independentQuestion == nil && repeatsOriginal == nil &&
            sideDispatchID == nil && sideReplyID == nil && sideReplyDigest == nil
    }

    /// Older hosts could split one supplement between two replies. Its
    /// fragments cannot be reconstructed or sent under the main approval.
    var legacyDelivery: Bool {
        independentQuestion != nil || repeatsOriginal != nil ||
            sideDispatchID != nil || sideReplyID != nil || sideReplyDigest != nil ||
            (display.answer != nil && !hostProgressOnly)
    }

    var steeringText: String? {
        guard display.mode == .steer, !legacyDelivery, !hostProgressOnly else { return nil }
        return display.text
    }
}

extension ContextRequest {
    var pendingQuestion: RunFollowUp? { followUps?.first(where: \.legacyDelivery) }
    var hasQuestion: Bool { pendingQuestion != nil }
}

extension ServerState {
    /// An interrupted legacy side reply cannot be completed on a new worker.
    func confirmMainContinuation(_ id: UUID, since _: Int) throws {
        guard context.requests[id]?.hasQuestion == false else { throw ObsoleteAttempt() }
    }
}
