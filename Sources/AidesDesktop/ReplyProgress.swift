import AidesCore
import Foundation

extension RunSummary {
    // Older servers may supply the origin only in a progress row or draft.
    func isReply(in chatID: UUID, to origin: UUID? = nil) -> Bool {
        isChatReply && self.chatID == chatID &&
            (origin == nil || inputMessageID == nil || inputMessageID == origin)
    }

    var isPendingReply: Bool { isChatReply && (status == .running || status == .queued) }
}

/// A resumed reply can belong to an earlier message in the same chat.
struct ChatReplyRows {
    private(set) var byOrigin: [UUID: RunSummary] = [:]
    private(set) var legacyErrors = [RunSummary]()
    private(set) var hasDetachedPending = false

    init(chat: Chat, tasks: [RunSummary], origins: [UUID: UUID]?) {
        for task in tasks where task.chatID == chat.id {
            let needsOrigin = task.hasOperations == true || (origins == nil && task.status != .completed)
            let origin = origins?[task.id] ?? (needsOrigin ? task.inputMessageID : nil)
            guard task.isReply(in: chat.id, to: origin) else { continue }
            if let origin {
                byOrigin[origin] = task
            } else if task.isPendingReply {
                hasDetachedPending = true
            } else if origins == nil && (task.status == .waiting || task.status == .failed) {
                legacyErrors.append(task)
            }
        }
    }

    static func inserting(_ draft: ReplyPreview?, in messages: [Message]) -> [Message] {
        guard let draft, let origin = messages.firstIndex(where: { $0.id == draft.originMessageID && $0.role == .user }),
              !messages.contains(where: { $0.id == draft.id }) else { return messages }
        var rows = messages
        rows.insert(Message(draft.text, role: .assistant, id: draft.id), at: origin + 1)
        return rows
    }
}

/// Coalesce fast changes in the collapsed line only. The detail view retains
/// the individual facts and never treats an elapsed interval as new evidence.
struct ReplyHeadline {
    private(set) var current: TaskProgress?
    private var shownAt = Date.distantPast

    mutating func receive(_ item: TaskProgress, now: Date) -> TimeInterval? {
        if item.status == .running, item.attemptID == current?.attemptID,
           current?.hasStep == true, now.timeIntervalSince(shownAt) < 5 {
            return 5 - now.timeIntervalSince(shownAt)
        }
        current = item
        shownAt = now
        return nil
    }

    static func showsSteps(_ task: RunSummary, event: TaskProgress?, now: Date) -> Bool {
        if task.status == .waiting || task.status.isTerminal { return true }
        return now.timeIntervalSince(task.updatedAt) >= 2 && event?.hasStep == true
    }
}

/// Steps are fetched only while the user has expanded a row. Never use a
/// summary ahead of the subscription to change status or enable another retry.
struct ReplyHistory {
    private(set) var events = [TaskProgress]()
    private(set) var truncated = false
    var after: Int { events.last?.sequence ?? 0 }

    mutating func append(_ page: TaskProgressPage, for task: RunSummary, origin: UUID) throws {
        guard let summary = page.summary, summary.taskID == task.id, summary.originMessageID == origin,
              task.isReply(in: summary.chatID, to: origin) else { throw ServerError.invalidResponse }
        if page.reset {
            events = [summary]
            truncated = true
            return
        }
        var sequence = after
        for item in page.events {
            guard item.workspaceID == summary.workspaceID, item.taskID == task.id, item.chatID == task.chatID,
                  item.originMessageID == origin, item.sequence > 0, item.sequence - 1 == sequence,
                  item.sequence <= summary.sequence else { throw ServerError.invalidResponse }
            sequence = item.sequence
        }
        guard !page.hasMore || sequence > after else { throw ServerError.invalidResponse }
        events += page.events
        if events.count > 100 {
            events.removeFirst(events.count - 100)
            truncated = true
        }
    }
}

extension TaskProgress {
    var hasStep: Bool {
        if operation != nil { return true }
        return switch phase {
        case .searching, .verified, .gap, .adjusted, .ready: true
        default: false
        }
    }

    var requiresReview: Bool { reason == .approvalChanged || reason == .invalidCheckpoint }

    var headline: LocalizedText {
        if let operation, status == .running { return operation.label }
        if operation != nil && status == .waiting { return "Project check paused" }
        return switch phase {
        case .queued: "Queued"
        case .started: "Reply started"
        case .resumed: "Queued to continue"
        case .searching: "Checking selected sources"
        case .verified: "Found evidence in the selected sources"
        case .gap: "Some evidence is still missing"
        case .adjusted: "Tried a different search"
        case .ready: "Preparing the reply"
        case .waiting:
            switch reason {
            case .approvalChanged: "Source access changed"
            case .invalidCheckpoint: "Saved steps could not be restored"
            default: "Reply interrupted"
            }
        case .completed:
            missing > 0 ? "Reply complete with evidence gaps" : "Reply steps"
        case .failed: "Reply failed"
        case .cancelled: "Reply stopped"
        }
    }
}
