import AidesCore
import Foundation

/// A projection is valid only together with its in-memory business state. A POST
/// can advance that state, but cannot acknowledge any events.
struct WorkspaceSync {
    enum Repair: Error, Equatable {
        case bootstrap
        case gap(task: UUID, after: Int, through: Int)
    }

    struct Merge {
        let sync: WorkspaceSync
        let state: AppState?
        let events: [TaskProgress]
    }

    private(set) var components: ComponentPublication?
    let supportsHomeAgent: Bool
    private(set) var cursor: SyncCursor
    private(set) var progress: [UUID: TaskProgress]
    private(set) var origins: [UUID: UUID]

    init(_ bootstrap: SyncBootstrap) {
        supportsHomeAgent = bootstrap.homeAgentVersion == 1
        components = bootstrap.components
        cursor = bootstrap.cursor
        progress = [:]
        origins = bootstrap.archivedProgress ?? [:]
        for item in bootstrap.progress where item.workspaceID == cursor.workspaceID {
            progress[item.taskID] = item
            origins[item.taskID] = item.originMessageID
        }
    }

    /// Work on value copies. Even a failure on the last event leaves both the
    /// cursor and all message insertions at their previous confirmed position.
    func merging(_ page: SyncPage, into current: AppState,
                 repairs: [UUID: [TaskProgress]] = [:]) throws -> Merge {
        guard !page.reset, page.cursor.workspaceID == cursor.workspaceID,
              page.cursor.generation == cursor.generation else { throw Repair.bootstrap }

        var next = self
        var state = current
        var position = cursor.position
        var events = [TaskProgress]()
        for commit in page.commits where commit.position > cursor.position {
            // The server returns an empty commit even when all its contents
            // are filtered. Only commit positions, not event counts, are dense.
            guard commit.position > 0, commit.position - 1 == position,
                  commit.revision >= commit.previousRevision else { throw Repair.bootstrap }
            position = commit.position
            if commit.revision > state.revision {
                guard commit.previousRevision == state.revision, !commit.invalidate else { throw Repair.bootstrap }
                for patch in commit.patches { try Self.apply(patch, to: &state) }
                if var metrics = commit.metrics {
                    // The journal records usage, not transient process statistics.
                    metrics.processMemoryBytes = state.metrics.processMemoryBytes
                    metrics.storageBytes = state.metrics.storageBytes
                    state.metrics = metrics
                }
                state.revision = commit.revision
            }
            for event in commit.events {
                let previous = next.progress[event.taskID]?.sequence ?? 0
                if event.sequence <= previous { continue }
                if event.sequence - 1 > previous {
                    for item in repairs[event.taskID] ?? [] where item.sequence > previous && item.sequence < event.sequence {
                        guard item.taskID == event.taskID else { throw Repair.bootstrap }
                        try next.record(item, in: state)
                        events.append(item)
                    }
                    let after = next.progress[event.taskID]?.sequence ?? 0
                    if after < event.sequence - 1 {
                        throw Repair.gap(task: event.taskID, after: after, through: event.sequence - 1)
                    }
                }
                try next.record(event, in: state)
                events.append(event)
            }
        }
        guard position == max(page.cursor.position, cursor.position),
              !page.hasMore || position > cursor.position,
              page.hasMore || page.revision <= state.revision else { throw Repair.bootstrap }
        if position > cursor.position {
            next.cursor = page.cursor
            if let components = page.components { next.components = components }
        }
        return Merge(sync: next, state: state.revision > current.revision ? state : nil, events: events)
    }

    private mutating func record(_ item: TaskProgress, in state: AppState) throws {
        guard item.workspaceID == cursor.workspaceID, item.sequence > 0,
              item.sequence - 1 == (progress[item.taskID]?.sequence ?? 0) else { throw Repair.bootstrap }
        if let previous = progress[item.taskID] {
            guard !previous.status.isTerminal, item.chatID == previous.chatID,
                  item.originMessageID == previous.originMessageID else { throw Repair.bootstrap }
            if previous.status == .running && item.attemptID != previous.attemptID { throw Repair.bootstrap }
        }
        progress[item.taskID] = item
        if !item.needsProgressRow(hasOperations: false),
           !state.tasks.contains(where: { $0.id == item.taskID && $0.hasOperations == true }) {
            origins[item.taskID] = nil
        } else if origins[item.taskID] == nil {
            origins[item.taskID] = item.originMessageID
        }
    }

    private static func apply(_ patch: ReplyPatch, to state: inout AppState) throws {
        guard let index = state.chats.firstIndex(where: { $0.id == patch.chatID }) else { throw Repair.bootstrap }
        if let task = patch.task {
            guard task.isReply(in: patch.chatID, to: patch.originMessageID) else { throw Repair.bootstrap }
            if let taskIndex = state.tasks.firstIndex(where: { $0.id == task.id }) {
                guard state.tasks[taskIndex].isReply(in: patch.chatID, to: patch.originMessageID)
                else { throw Repair.bootstrap }
                state.tasks[taskIndex] = task
            } else {
                state.tasks.append(task)
            }
        }
        state.chats[index].modelID = patch.modelID
        if let message = patch.message,
           let prior = state.chats[index].messages.first(where: { $0.id == message.id }) {
            // An append-only delta must not replace a revision, restore expired
            // private data or silently keep an older, more privileged projection.
            guard prior == message else { throw Repair.bootstrap }
        } else if let message = patch.message {
            switch message.role {
            case .user:
                guard message.id == patch.originMessageID else { throw Repair.bootstrap }
                state.chats[index].messages.append(message)
            case .assistant:
                guard message.id == patch.task?.id, let origin = state.chats[index].messages.firstIndex(where: {
                    $0.id == patch.originMessageID && $0.role == .user
                }) else { throw Repair.bootstrap }
                state.chats[index].messages.insert(message, at: origin + 1)
            case .system:
                throw Repair.bootstrap
            }
        }
        if let title = patch.title {
            state.chats[index].applyAutomaticTitle(title, firstMessageID: patch.originMessageID)
            guard state.chats[index].title == title else { throw Repair.bootstrap }
        }
    }
}

/// Preview and change polls race. A draft can arrive just before its claim, so
/// retain a pending candidate but display it only under the matching owner.
struct ReplyDrafts {
    private var candidates = [ReplyPreview]()

    mutating func receive(_ draft: ReplyPreview) {
        if let previous = candidates.first(where: { $0.id == draft.id && $0.ownerAttemptID == draft.ownerAttemptID }),
           let generation = previous.streamGeneration {
            guard let incoming = draft.streamGeneration, incoming >= generation,
                  incoming != generation || previous.attemptID == draft.attemptID else { return }
            // ReplyEvents only appends within a stream. A delayed poll cannot
            // retract visible text. Replanning starts a separate generation.
            if incoming == generation {
                guard draft.chatID == previous.chatID, draft.originMessageID == previous.originMessageID,
                      draft.text.utf8.count > previous.text.utf8.count,
                      draft.text.utf8.starts(with: previous.text.utf8) else { return }
            }
        }
        candidates.removeAll { $0.id == draft.id && $0.ownerAttemptID == draft.ownerAttemptID }
        candidates.insert(draft, at: 0)
        if candidates.count > 2 { candidates.removeLast() }
    }

    mutating func discardStopped(in state: AppState) {
        candidates.removeAll { draft in
            state.tasks.contains {
                $0.id == draft.id && (!$0.isReply(in: draft.chatID, to: draft.originMessageID) ||
                    $0.status.isTerminal || $0.status == .waiting)
            }
        }
    }

    func preview(for chat: UUID, in state: AppState, progress: [UUID: TaskProgress]?) -> ReplyPreview? {
        candidates.first { draft in
            guard !draft.text.isEmpty, draft.chatID == chat,
                  state.tasks.contains(where: {
                      $0.id == draft.id && $0.status == .running && $0.isReply(in: chat, to: draft.originMessageID) &&
                          ($0.followUpAttemptID == nil || $0.followUpAttemptID == draft.ownerAttemptID)
                  })
            else { return false }
            // Polls can cross in transit. Once a correction is visible, a
            // delayed earlier preview must never reappear, even after apply.
            guard !state.chatFollowUps.contains(where: {
                $0.taskID == draft.id && $0.chatID == chat && $0.originMessageID == draft.originMessageID &&
                    $0.mode == .steer && $0.replacesDraft == true && $0.sequence > (draft.steeringSequence ?? 0)
            }) else { return false }
            guard let progress else { return true }
            guard let owner = progress[draft.id], let attemptID = owner.attemptID else { return false }
            return owner.status == .running && owner.chatID == chat && owner.originMessageID == draft.originMessageID &&
                attemptID == draft.ownerAttemptID && draft.streamGeneration != nil
        }
    }
}

extension AppState {
    /// Remove the actual bytes from the in-memory projection. Also run on
    /// interrupted long polls, when a revocation can no longer reach us.
    @discardableResult
    mutating func expirePrivateReplies(through now: Date = .now) -> Date? {
        var next: Date?
        for i in chats.indices {
            for j in chats[i].messages.indices {
                guard let expiry = chats[i].messages[j].privateReplyExpiry else { continue }
                if expiry <= now || expiry.timeIntervalSince(now) > 900 {
                    chats[i].messages[j].discardPrivateReply()
                } else {
                    next = min(next ?? expiry,expiry)
                }
            }
        }
        return next
    }
}
