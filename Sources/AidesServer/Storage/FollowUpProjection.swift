import AidesCore
import Foundation

extension ContextRequest {
    /// ChatHistory still bounds the scan at this request's own original
    /// message. This clock is only for the completion of earlier replies.
    var historyEnd: Int { queuedAfter == nil ? cutoff : queueHistoryRevision ?? cutoff }
    var followUpTarget: UUID? { pendingFollowUpAttemptID ?? attemptID }
}

extension ServerState {
    /// Rebuild the links in append order at startup. A missing predecessor,
    /// reassigned child or changed queue position cannot broaden replay.
    func validateFollowUps(for run: Run, request: ContextRequest?, original: Message,
                           links: inout [UUID: RunFollowUp]) throws {
        let invalid = StorageError("Invalid follow-up receipt or queue association.")
        guard let request, let basis = request.basis else { throw invalid }
        // A follow-up receipt records the reviewed settings revision even
        // when the original message did not grant use of the preference.
        func matchesReview(_ item: RunFollowUp) -> Bool {
            let revision = basis.approvedCloud ? request.preferenceRevision : nil
            return item.cloudModel == (basis.approvedCloud ? basis.target : nil) &&
                item.cloudPreferenceRevision == revision &&
                (basis.cloudPreferenceRevision == nil || basis.cloudPreferenceRevision == revision)
        }
        if let item = links.removeValue(forKey: run.id) {
            let receipt = item.display
            guard request.queuedAfter == receipt.taskID, run.chatID == receipt.chatID, original.id == receipt.id,
                  original.text == receipt.text, request.deviceID == item.deviceID, run.submissionID == item.requestID,
                  run.submissionDigest == item.digest, matchesReview(item) else { throw invalid }
            switch receipt.status {
            case .queued:
                guard run.status == .queued, request.queueHistoryRevision == nil else { throw invalid }
            case .withdrawn:
                guard run.status.isTerminal, request.queueHistoryRevision == nil else { throw invalid }
            case .started:
                guard let end = request.queueHistoryRevision, end >= request.cutoff, end <= app.revision else { throw invalid }
            default: throw invalid
            }
        } else if request.queuedAfter != nil || request.queueHistoryRevision != nil { throw invalid }
        guard let items = request.followUps else { return }
        guard items.count <= 24, items.reduce(0, { $0 + $1.display.text.utf8.count }) <= 32768 else { throw invalid }
        var ids = Set<UUID>()
        for (index, item) in items.enumerated() {
            let receipt = item.display
            guard receipt.sequence == index + 1, receipt.taskID == run.id, receipt.chatID == run.chatID,
                  receipt.originMessageID == original.id, ids.insert(receipt.id).inserted,
                  receipt.id == ChatSubmission.messageID(device: item.deviceID, chat: run.chatID, request: item.requestID),
                  !receipt.text.isEmpty, receipt.text.count <= 4000, item.digest.utf8.count == 64,
                  matchesReview(item) else { throw invalid }
            if item.independentQuestion == true {
                guard receipt.mode == .steer, item.cloudModel == nil else { throw invalid }
                // A recorded dispatch without a response is an uncertain
                // delivery. Preserve that state and never retry it as new.
                if let id = item.sideDispatchID {
                    guard let call = context.calls[id], call.taskID == run.id, call.modelID == run.modelID,
                          call.purpose == .reply, call.dispatchedAt != nil, id != request.steeredReplyID,
                          item.sideReplyID == nil || (item.sideReplyID == id && call.receivedAt != nil)
                    else { throw invalid }
                } else if item.sideReplyID != nil { throw invalid }
                if receipt.status == .applied && (item.sideReplyID == nil || receipt.answer == nil) { throw invalid }
            } else if item.sideReplyID != nil || item.sideDispatchID != nil { throw invalid }
            switch receipt.mode {
            case .queue:
                guard let child = receipt.queuedTaskID, links[child] == nil, receipt.progress == nil,
                      receipt.answer == nil, receipt.continued == nil else { throw invalid }
                links[child] = item
            case .steer:
                guard receipt.queuedTaskID == nil, let event = receipt.progress,
                      event.workspaceID == workspaceID, event.chatID == run.chatID, event.taskID == run.id,
                      event.originMessageID == original.id, event.matchesFollowUpTarget(receipt.attemptID),
                      receipt.status == .applied || receipt.status == .unapplied ||
                          (!run.status.isTerminal && receipt.status == .received) else { throw invalid }
            }
        }
    }

    /// The sequence is scoped to the original run, across attempts and
    /// submitting devices. Queued work does not consume steering messages.
    mutating func markSteering(_ id: UUID, through sequence: Int, as status: ChatFollowUpStatus) throws {
        guard status == .applied || status == .unapplied,
              var additions = context.requests[id]?.followUps, sequence > 0,
              sequence <= additions.count, additions[sequence - 1].display.mode == .steer,
              additions[sequence - 1].independentQuestion != true
        else { throw ObsoleteAttempt() }
        var changed = false
        for i in 0..<sequence where additions[i].display.mode == .steer && additions[i].independentQuestion != true &&
            additions[i].display.status == .received {
            additions[i].display.status = status
            changed = true
        }
        if changed {
            context.requests[id]?.followUps = additions
            context.followUpRevision = app.revision + 1
        }
    }

    mutating func reflectFollowUpTransition(_ task: Run) {
        guard let request = context.requests[task.id] else { return }
        if task.status == .queued && request.attemptID != nil {
            // Bind a refreshed approval to the attempt the worker will take.
            // Re-bootstrap peers instead of changing historical progress.
            context.requests[task.id]?.pendingFollowUpAttemptID = UUID()
            context.followUpRevision = app.revision + 1
        } else if request.pendingFollowUpAttemptID != nil {
            context.requests[task.id]?.pendingFollowUpAttemptID = nil
        }
        if let parent = request.queuedAfter,
           task.status == .running || task.status.isTerminal,
           let index = context.requests[parent]?.followUps?.firstIndex(where: {
               $0.display.queuedTaskID == task.id && $0.display.status == .queued
           }) {
            context.requests[parent]?.followUps?[index].display.status =
                task.status == .running ? .started : .withdrawn
            context.followUpRevision = app.revision + 1
        }
        if task.status.isTerminal, var items = request.followUps {
            for i in items.indices where items[i].display.status == .received {
                items[i].display.status = .unapplied
            }
            context.requests[task.id]?.followUps = items
            context.followUpRevision = app.revision + 1
        }
    }
}
