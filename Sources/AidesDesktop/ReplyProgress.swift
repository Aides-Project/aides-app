import AidesCore
import Foundation

extension RunSummary {
    // Older servers may supply the origin only in a progress row or draft.
    func isReply(in chatID: UUID, to origin: UUID? = nil) -> Bool {
        isChatReply && self.chatID == chatID &&
            (origin == nil || inputMessageID == nil || inputMessageID == origin)
    }

    // A migrated reply may have no progress ledger. Only the host can
    // classify the original approval, never the wording or selected model.
    var needsFreshMessage: Bool { status == .waiting && reselectForNewMessage == true }

    var isPendingReply: Bool { isChatReply && (status == .running || status == .queued) }

    func showsOperationDetails(editSummary: Bool, event: TaskProgress?) -> Bool {
        guard projectEditReview != true else { return false }
        return event?.operation != nil || (hasOperations == true && (!editSummary || hasOperationDetails == true))
    }

    // Waiting for an edit decision and waiting after an interruption have
    // different controls. Mixed runs already have their own operation row.
    func editInterruption(event: TaskProgress?) -> EditInterruption? {
        guard isChatReply, projectEditReview == false, status == .waiting || status == .failed,
              !showsOperationDetails(editSummary: true, event: event) else { return nil }
        if let issue = projectEditPlanningIssue { return .planning(issue) }
        if event?.unresolvedDelivery == true { return .unconfirmed }
        if event?.requiresReview == true { return .review }
        return .interrupted
    }
}

enum EditInterruption: Equatable {
    case planning(ProjectEditPlanningIssue)
    case unconfirmed, review, interrupted

    var guidance: String {
        switch self {
        case .planning(let issue):
            L10n.error(issue.rawValue)
        case .unconfirmed:
            ccText("Delivery is unconfirmed and may count toward usage. Check the target files before sending another request.",
                   "尚未确认请求是否送达，可能已计入用量。请先核对目标文件，再决定是否另发请求。")
        case .review:
            ccText("Check the target files, folder access and sources before sending a new message.",
                   "请先核对目标文件、文件夹权限和来源，再发送新消息。")
        case .interrupted:
            ccText("Check the target files, model and connection before sending a new message.",
                   "请先核对目标文件，检查模型和连接，再发送新消息。")
        }
    }
}

/// A resumed reply can belong to an earlier message in the same chat.
struct ChatReplyRows {
    private(set) var byOrigin: [UUID: RunSummary] = [:]
    private(set) var byAnswer: [UUID: RunSummary] = [:]
    private(set) var confirmedNoSubtasks = Set<UUID>()
    private(set) var legacyErrors = [RunSummary]()
    private(set) var hasDetachedPending = false

    init(chat: Chat, tasks: [RunSummary], origins: [UUID: UUID]?,
         workspaceID: UUID? = nil, project: Project? = nil) {
        // Route a task once, never by proximity or message text. Legacy
        // replies have no host-projected turn and keep the original row.
        var users = Set<UUID>()
        var answers = [UUID: Int]()
        if workspaceID != nil {
            for (index, message) in chat.messages.enumerated() {
                guard message.handoff == nil, message.privateReplyExpiry == nil else { continue }
                if message.role == .user { users.insert(message.id) }
                if message.role == .assistant, message.turnIdentity != nil {
                    answers[message.id] = index
                }
            }
        }
        for task in tasks where task.chatID == chat.id {
            let needsOrigin = task.hasOperations == true || task.needsFreshMessage ||
                (origins == nil && task.status != .completed)
            let origin = origins?[task.id] ?? (needsOrigin ? task.inputMessageID : nil)
            guard task.isReply(in: chat.id, to: origin) else { continue }
            // A short completed reply may have no progress row. Its host
            // receipt still binds the original and answer independently.
            let attested = task.noSubtasksDispatched == true && chat.archivedAt == nil
            if task.status == .completed, origins?[task.id] != nil || attested,
               let index = answers[task.id], let turn = chat.messages[index].turnIdentity {
                guard let origin = origin ?? task.inputMessageID, users.contains(origin), task.inputMessageID == origin,
                      turn.originMessageID == origin, turn.taskID == task.id,
                      turn.chatID == chat.id, turn.workspaceID == workspaceID,
                      turn.projectID == chat.projectID else { continue }
                if let projectID = chat.projectID {
                    guard let project, project.id == projectID, project.areaID == turn.areaID,
                          chat.areaID == nil || chat.areaID == project.areaID else { continue }
                } else if turn.areaID != chat.areaID { continue }
                if origins?[task.id] != nil { byAnswer[task.id] = task }
                else if needsOrigin { byOrigin[origin] = task }
                if attested, ChatReplyResultSlot.confirmsNoSubtasks(
                    task, message: chat.messages[index], chat: chat.id, workspaceID: workspaceID
                ) {
                    confirmedNoSubtasks.insert(task.id)
                }
            } else if let origin {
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
        if task.status == .waiting || task.status.isTerminal || task.hasOperations == true ||
           event?.validatedSubagents(for: task) != nil { return true }
        return now.timeIntervalSince(task.updatedAt) >= 2 && event?.hasStep == true
    }
}

/// Steps are fetched only while the user has expanded a row. Never use a
/// summary ahead of the subscription to change status or enable another retry.
struct ReplyHistory {
    private(set) var events = [TaskProgress]()
    private(set) var truncated = false
    var after: Int { events.last?.sequence ?? 0 }

    mutating func append(_ page: TaskProgressPage, for task: RunSummary, origin: UUID,
                         turn: ChatTurnIdentity? = nil) throws {
        guard let summary = page.summary, summary.taskID == task.id, summary.originMessageID == origin,
              summary.sequence > 0, summary.status == task.status, page.events.count <= 100,
              events.last.map({ $0.workspaceID == summary.workspaceID }) ?? true,
              task.isReply(in: summary.chatID, to: origin) else { throw ServerError.invalidResponse }
        if let turn, !summary.isResult(for: turn) { throw ServerError.invalidResponse }
        if page.reset {
            guard !page.hasMore, page.events.isEmpty, summary.sequence >= after,
                  events.last?.status.isTerminal != true || events.last == summary else {
                throw ServerError.invalidResponse
            }
            events = [summary]
            truncated = true
            return
        }
        var sequence = after
        var previous = events.last
        var stepIDs = Set(events.compactMap(\.stepID))
        for item in page.events {
            guard item.workspaceID == summary.workspaceID, item.taskID == task.id, item.chatID == task.chatID,
                  item.originMessageID == origin, item.sequence > 0, item.sequence - 1 == sequence,
                  item.sequence <= summary.sequence, previous?.status.isTerminal != true,
                  previous?.status != .running || item.attemptID == previous?.attemptID,
                  item.stepID.map({ stepIDs.insert($0).inserted }) ?? true else { throw ServerError.invalidResponse }
            sequence = item.sequence
            previous = item
        }
        if page.hasMore {
            guard sequence > after, sequence < summary.sequence else { throw ServerError.invalidResponse }
        } else {
            guard previous == summary else { throw ServerError.invalidResponse }
        }
        events += page.events
        if events.count > 100 {
            events.removeFirst(events.count - 100)
            truncated = true
        }
    }
}

extension ReplyHistory {
    struct Activity: Identifiable {
        var id: Int { event.sequence }
        let event: TaskProgress
        let title: LocalizedText
        let interruptedSubagents: [SubagentProgress]?
    }

    /// Count starts only if the journal prefix is available. The workers have
    /// their own disclosure, so their snapshots do not duplicate the parent.
    var activity: [Activity] {
        var attempts: Set<UUID> = []
        var previous: TaskProgress?
        return events.compactMap { event in
            defer { previous = event }
            if event.status == .running && event.workers != nil { return nil }
            if event.status == .running, event.phase == .searching,
               let children = event.subagents, children != previous?.subagents { return nil }
            let title: LocalizedText
            if event.phase == .started, !truncated, let id = event.attemptID {
                attempts.insert(id)
                title = "Attempt \(attempts.count)"
            } else if event.phase == .completed {
                title = "Reply saved"
            } else if let operation = event.operation, event.phase == .verified {
                title = operation.label
            } else {
                title = event.headline
            }
            // Resuming clears live child state. Keep the prior, closed snapshot
            // with the interruption without reviving any cancellation controls.
            var interrupted: [SubagentProgress]?
            if event.phase == .waiting, event.status == .waiting, let attempt = event.attemptID,
               attempt != events.last?.attemptID, let children = event.subagents,
               SubagentProgress.valid(children, status: .waiting) {
                interrupted = children
            }
            return Activity(event: event, title: title, interruptedSubagents: interrupted)
        }
    }
}

extension TaskProgress {
    func isResult(for turn: ChatTurnIdentity) -> Bool {
        status == .completed && phase == .completed && ChatResultIdentity(self, turn: turn) != nil
    }

    func belongs(to task: RunSummary, workspace: UUID?, origin: UUID) -> Bool {
        sequence > 0 && workspaceID == workspace && taskID == task.id &&
            task.isReply(in: chatID, to: origin) && originMessageID == origin && task.status == status
    }

    var hasStep: Bool {
        if operation != nil { return true }
        return switch phase {
        case .searching, .verified, .gap, .adjusted, .ready: true
        default: false
        }
    }

    var unresolvedDelivery: Bool { status == .waiting && reason == .deliveryUnknown }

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
