import AidesCore
import Foundation
import Vapor

extension AidesService {
    func bootstrap(deviceID: UUID) async throws -> SyncBootstrap {
        let metrics = liveMetrics()
        return try await store.inspect { state, tx in
            try state.requirePairedDevice(deviceID)
            let ledger = TaskLedger(tx)
            let cursor = try ledger.head().cursor
            let active = try state.runs.compactMap { task -> TaskProgress? in
                guard !task.status.isTerminal,
                      let item = try ledger.summary(task.id)?.display, state.visible(item) else { return nil }
                return item
            }
            var archived: [UUID: UUID] = [:]
            let visible = Dictionary(uniqueKeysWithValues: state.runs.filter { $0.status.isTerminal }.map { ($0.id, $0) })
            if !visible.isEmpty {
                for bytes in try tx.rows("SELECT payload FROM sync_v1_summary") {
                    let item = try ledger.decoder.decode(TaskSummary.self, from: bytes).display
                    if let run = visible[item.taskID], run.inputMessageID == item.originMessageID,
                       run.chatID == item.chatID, run.status == item.status, item.workspaceID == cursor.workspaceID,
                       item.needsProgressRow(hasOperations: run.summary().hasOperations == true) {
                        archived[item.taskID] = item.originMessageID
                    }
                }
            }
            var snapshot = state.chatState(for: deviceID)
            snapshot.metrics.processMemoryBytes = metrics.memory
            snapshot.metrics.storageBytes = metrics.storage
            return SyncBootstrap(state: snapshot, cursor: cursor, progress: active,
                                 archivedProgress: archived.isEmpty ? nil : archived, homeAgentVersion: 1,
                                 components: state.componentPublication(for: deviceID))
        }
    }

    func changes(after cursor: SyncCursor?, deviceID: UUID, timeout: Duration = .seconds(15)) async throws -> SyncPage {
        let deadline = ContinuousClock.now + timeout
        // Registration precedes the first read. The final read also covers a
        // missing wakeup and a revocation racing the timeout.
        if timeout <= .zero { return try await readPage(cursor, deviceID) }
        return try await store.observingWrites { writes in
            try await poll(cursor, deviceID, until: deadline, writes: writes)
        }
    }

    private func poll(_ cursor: SyncCursor?, _ deviceID: UUID, until deadline: ContinuousClock.Instant,
                      writes: AsyncStream<Void>) async throws -> SyncPage {
        try await withThrowingTaskGroup(of: SyncPage?.self) { group in
            group.addTask {
                let first = try await readPage(cursor, deviceID)
                if first.reset || !first.commits.isEmpty || .now >= deadline { return first }
                #if DEBUG
                if ProcessInfo.processInfo.environment["AIDES_TEST_SYNC_WAITING"] == "1" {
                    try Data().write(to: host.directory.appending(path: "sync-waiting"))
                }
                #endif
                for await _ in writes {
                    try Task.checkCancellation()
                    let page = try await readPage(cursor, deviceID)
                    if page.reset || !page.commits.isEmpty { return page }
                }
                return nil
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                return nil
            }
            defer { group.cancelAll() }
            let page = try await group.next() ?? nil
            try Task.checkCancellation()
            if let page { return page }
            return try await readPage(cursor, deviceID)
        }
    }

    private func readPage(_ cursor: SyncCursor?, _ deviceID: UUID) async throws -> SyncPage {
        try await store.inspect { state, tx in
            try state.requirePairedDevice(deviceID)
            let ledger = TaskLedger(tx)
            let head = try ledger.head()
            func reset() -> SyncPage {
                SyncPage(cursor: head.cursor, revision: head.revision, hasMore: false, reset: true, commits: [])
            }
            guard let cursor, cursor.workspaceID == state.workspaceID, cursor.generation == head.generation,
                  cursor.position >= head.floor, cursor.position <= head.position else { return reset() }
            var position = cursor.position
            var commits = [SyncCommit]()
            var componentChange = false
            var size = 512
            let rows = try tx.rows("SELECT payload FROM sync_v1_log WHERE pos>? ORDER BY pos LIMIT 100",
                                   [.number(position)])
            for row in rows {
                guard let entry = try? ledger.decoder.decode(JournalEntry.self, from: row),
                      entry.position == position + 1 else { return reset() }
                let commit = state.project(entry, deviceID: deviceID)
                size += try ledger.encoder.encode(commit).count + 1
                if size > 4 * 1024 * 1024 {
                    if commits.isEmpty { return reset() }
                    break
                }
                if entry.componentChange == true { componentChange = true }
                commits.append(commit)
                position = entry.position
            }
            if position < head.position && commits.isEmpty { return reset() }
            let next = SyncCursor(workspaceID: cursor.workspaceID, generation: cursor.generation, position: position)
            return SyncPage(cursor: next, revision: head.revision, hasMore: position < head.position,
                            reset: false, commits: commits,
                            components: componentChange ? state.componentPublication(for: deviceID) : nil)
        }
    }

    func taskProgress(_ task: UUID, after: Int, deviceID: UUID) async throws -> TaskProgressPage {
        try await store.inspect { state, tx in
            try state.requirePairedDevice(deviceID)
            let ledger = TaskLedger(tx)
            guard let summary = try ledger.summary(task)?.display, state.visible(summary) else { throw Abort(.notFound) }
            let rows = try tx.rows("SELECT payload FROM sync_v1_events WHERE task=? AND seq>? ORDER BY seq LIMIT 100",
                                   [.id(task), .number(Int64(after))])
            let events = try rows.map { try ledger.decoder.decode(TaskProgress.self, from: $0) }
            var sequence = after
            for event in events where sequence >= 0 && sequence < summary.sequence {
                guard state.visible(event), event.sequence == sequence + 1 else { break }
                sequence += 1
            }
            let reset = after < 0 || after > summary.sequence || sequence - after != events.count ||
                (events.isEmpty && after != summary.sequence)
            return TaskProgressPage(summary: summary, events: reset ? [] : events,
                                    reset: reset, hasMore: !reset && sequence < summary.sequence)
        }
    }
}

private extension ServerState {
    func visible(_ item: TaskProgress) -> Bool {
        item.workspaceID == workspaceID &&
            runs.contains { $0.id == item.taskID && $0.chatID == item.chatID && $0.inputMessageID == item.originMessageID } &&
            app.chats.contains { $0.id == item.chatID }
    }

    func project(_ entry: JournalEntry, deviceID: UUID) -> SyncCommit {
        let events = entry.events.filter(visible)
        var patches = [ReplyPatch]()
        var invalidate = entry.invalidate
        let displays = handoffDisplays(for: deviceID, matching: Set(entry.changes.compactMap(\.messageID)))
        for change in entry.changes {
            guard let chat = app.chats.first(where: { $0.id == change.chatID }) else { continue }
            var summary: RunSummary?
            if let task = change.task {
                guard let event = events.first(where: { $0.taskID == task.id }) else { continue }
                guard event.chatID == chat.id, event.originMessageID == change.origin,
                      var metadata = task.projected(for: event) else {
                    invalidate = true
                    continue
                }
                projectReviewedContinuation(&metadata, event: event)
                if context.requests[task.id]?.selection?.chatBrowse != nil { metadata.chatBrowse = true }
                if let tools = context.requests[task.id]?.selection?.agentTools {
                    metadata.agentWeb = tools.web
                    metadata.agentTerminal = tools.terminal
                }
                if metadata.status == .running, let pin = context.requests[task.id],
                   let offer = pin.ordinaryHostOffer, offer == agentToolOffer(for: pin.deviceID) {
                    metadata.agentActionReview = true
                }
                if !metadata.status.isTerminal {
                    metadata.followUpModes = context.requests[task.id]?.followUpModes(in: self)
                }
                summary = metadata
            }
            var body: Message?
            if let id = change.messageID {
                guard var metadata = summary, let message = chat.messages.first(where: { $0.id == id }),
                      (id == change.origin && message.role == .user && metadata.status == .queued) ||
                        (id == metadata.id && message.role == .assistant && metadata.status == .completed) else {
                    invalidate = true
                    continue
                }
                let answer = projectedMessage(message, chatID: chat.id, deviceID: deviceID, handoff: displays[id])
                metadata.noSubtasksDispatched = projectedNoSubtasks(metadata, in: chat, original: message, answer: answer)
                summary = metadata
                body = answer
            }
            patches.append(.init(task: summary, chatID: change.chatID, originMessageID: change.origin,
                                 message: body, title: change.title, modelID: change.modelID))
        }
        return SyncCommit(position: entry.position, previousRevision: entry.previousRevision, revision: entry.revision,
                          events: events, patches: patches, metrics: entry.metrics, invalidate: invalidate)
    }
}
