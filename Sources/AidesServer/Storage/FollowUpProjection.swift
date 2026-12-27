import AidesCore
import Foundation

extension ContextRequest {
    /// ChatHistory still bounds the scan at this request's own original
    /// message. This clock is only for the completion of earlier replies.
    var historyEnd: Int { queuedAfter == nil ? cutoff : queueHistoryRevision ?? cutoff }
}

extension ServerState {
    /// The sequence is scoped to the original run, across attempts and
    /// submitting devices. Queued work does not consume steering messages.
    mutating func markSteering(_ id: UUID, through sequence: Int, as status: ChatFollowUpStatus) throws {
        guard status == .applied || status == .unapplied,
              var additions = context.requests[id]?.followUps, sequence > 0,
              sequence <= additions.count, additions[sequence - 1].display.mode == .steer
        else { throw ObsoleteAttempt() }
        var changed = false
        for i in 0..<sequence where additions[i].display.mode == .steer &&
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
