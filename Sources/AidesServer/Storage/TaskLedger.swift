import AidesCore
import Foundation

/// A journal entry holds only message references. Body projection is a separate,
/// authorized read. No historic conversation, grant or model prompt is copied.
struct JournalEntry: Codable {
    struct Change: Codable {
        let task: RunSummary?
        let chatID: UUID
        let origin: UUID
        let messageID: UUID?
        let title: String?
        let modelID: UUID?
    }
    let position: Int64
    let previousRevision: Int
    let revision: Int
    var events: [TaskProgress] = []
    var changes: [Change] = []
    var metrics: UsageMetrics?
    var invalidate = false
    var componentChange: Bool?
}

/// Summary is separate from the public event and from private evidence.
struct TaskSummary: Codable {
    let display: TaskProgress
    let step: Int
    let checkpointStep: Int?
    var waits: Int?
    var checkpointDigest: String?
    /// Survives retry even when old journal entries have been compacted.
    var subagentAttempt: UUID?
    /// Only the digest is retained here. The temporary assignment inbox
    /// is never part of a public progress event or a sync response.
    var teamDigest: String?
}

struct TaskLedger {
    struct Head: Codable {
        let workspaceID: UUID
        let generation: UUID
        var position: Int64
        var revision: Int
        var floor: Int64
        var cursor: SyncCursor { .init(workspaceID: workspaceID, generation: generation, position: position) }
    }

    let tx: StoreTransaction
    let encoder = AppJSON.encoder()
    let decoder = AppJSON.decoder()

    init(_ tx: StoreTransaction) { self.tx = tx }

    private func install() throws {
        try tx.write("CREATE TABLE IF NOT EXISTS operation_v1 (task TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        try tx.write("CREATE TABLE IF NOT EXISTS sync_v1_head (id INTEGER PRIMARY KEY, payload BLOB NOT NULL)")
        try tx.write("CREATE TABLE IF NOT EXISTS sync_v1_log (pos INTEGER PRIMARY KEY, payload BLOB NOT NULL)")
        try tx.write("""
            CREATE TABLE IF NOT EXISTS sync_v1_events (
              task TEXT, seq INTEGER, pos INTEGER, transition TEXT NOT NULL, payload BLOB NOT NULL,
              PRIMARY KEY(task,seq), UNIQUE(task,transition))
            """)
        try tx.write("CREATE INDEX IF NOT EXISTS sync_v1_pos ON sync_v1_events(pos)")
        try tx.write("CREATE TABLE IF NOT EXISTS sync_v1_summary (task TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        try tx.write("CREATE TABLE IF NOT EXISTS sync_v1_checkpoint (task TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        try tx.write("CREATE TABLE IF NOT EXISTS subagent_v2 (task TEXT PRIMARY KEY, payload BLOB NOT NULL)")
    }

    func head() throws -> Head {
        guard let row = try tx.rows("SELECT payload FROM sync_v1_head WHERE id=1").first else {
            throw StorageError("Workspace synchronization has not been initialized.")
        }
        return try decoder.decode(Head.self, from: row)
    }

    private func save(_ head: Head) throws {
        try tx.write("INSERT OR REPLACE INTO sync_v1_head VALUES (1, ?)", [.blob(try encoder.encode(head))])
    }

    func summary(_ task: UUID) throws -> TaskSummary? {
        try tx.rows("SELECT payload FROM sync_v1_summary WHERE task=?", [.id(task)]).first.map {
            try decoder.decode(TaskSummary.self, from: $0)
        }
    }

    func append(_ event: TaskProgress, to entry: inout JournalEntry, step: Int, checkpointStep: Int?,
                teamDigest: String? = nil, checkpointDigest: String? = nil) throws {
        let key = event.stepID?.uuidString ?? "revision-\(entry.revision)-\(event.phase.rawValue)"
        try tx.write("INSERT INTO sync_v1_events VALUES (?,?,?,?,?)",
                     [.id(event.taskID), .number(Int64(event.sequence)), .number(entry.position), .text(key),
                      .blob(try encoder.encode(event))])
        let old = try summary(event.taskID)
        var summary = TaskSummary(display: event, step: step, checkpointStep: checkpointStep)
        summary.waits = (old?.waits ?? 0) + (event.status == .waiting ? 1 : 0)
        summary.subagentAttempt = old?.subagentAttempt ?? (event.subagents == nil ? nil : event.attemptID)
        if let teamDigest {
            guard event.subagents?.first?.continuing == true, event.attemptID != nil,
                  event.status == .running else { throw CheckpointError() }
            summary.subagentAttempt = event.attemptID
            summary.teamDigest = teamDigest
        } else {
            summary.teamDigest = old?.teamDigest
        }
        if summary.teamDigest != nil,
           event.status.isTerminal || event.reason == .approvalChanged || event.reason == .invalidCheckpoint {
            summary.teamDigest = nil
            try tx.write("DELETE FROM subagent_v2 WHERE task=?", [.id(event.taskID)])
        }
        // Only the writer of fresh checkpoint bytes can supply a new digest.
        // Retrying a task can pass through the previous step number again.
        if checkpointStep != nil { summary.checkpointDigest = checkpointDigest ?? old?.checkpointDigest }
        try tx.write("INSERT OR REPLACE INTO sync_v1_summary VALUES (?,?)",
                     [.id(event.taskID), .blob(try encoder.encode(summary))])
        if event.status.isTerminal {
            try tx.write("DELETE FROM sync_v1_checkpoint WHERE task=?", [.id(event.taskID)])
        }
        entry.events.append(event)
    }

    func commit(_ entry: JournalEntry, after previous: Head) throws {
        var head = previous
        head.position = entry.position
        head.revision = entry.revision
        try tx.write("INSERT INTO sync_v1_log VALUES (?,?)", [.number(entry.position), .blob(try encoder.encode(entry))])
        // Never split a transaction, even when revocation affects multiple tasks.
        if head.position - head.floor >= 10_256 {
            try compact(&head, keeping: 10_000)
        } else {
            try save(head)
        }
    }

    func compact(_ head: inout Head, keeping count: Int64) throws {
        head.floor = max(head.floor, head.position - max(1, count))
        try tx.write("DELETE FROM sync_v1_events WHERE pos<=?", [.number(head.floor)])
        try tx.write("DELETE FROM sync_v1_log WHERE pos<=?", [.number(head.floor)])
        try save(head)
    }

    func start(_ state: ServerState, workspace: UUID) throws {
        try install()
        let old = try? head()
        if let old, old.workspaceID == workspace, old.revision == state.app.revision,
           old.floor >= 0, old.position >= old.floor,
           try tx.number("SELECT count(*) FROM sync_v1_log") == old.position - old.floor,
           try tx.number("SELECT coalesce(max(pos),0) FROM sync_v1_log") == old.position { return }
        if tx.upgradingWorkspace {
            // Creating an initial ledger is safe for pre-sync workspaces. Never
            // rebuild an inconsistent journal as a side effect of upgrading.
            for table in ["head", "log", "events", "summary", "checkpoint"] {
                guard try tx.number("SELECT EXISTS(SELECT 1 FROM sync_v1_\(table))") == 0 else {
                    throw StorageError("Cannot upgrade an inconsistent sync journal. The original workspace was preserved.")
                }
            }
        } else {
            for table in ["events", "log"] { try tx.write("DELETE FROM sync_v1_\(table)") }
        }
        // A missing head can be a log rebuild. Preserve same-workspace
        // checkpoints and task sequences even if the journal was lost.
        let priorWorkspace: UUID?
        if let old { priorWorkspace = old.workspaceID }
        else if let row = try tx.rows("SELECT payload FROM sync_v1_summary LIMIT 1").first {
            priorWorkspace = try decoder.decode(TaskSummary.self, from: row).display.workspaceID
        } else { priorWorkspace = nil }
        if let priorWorkspace, priorWorkspace != workspace {
            for table in ["summary", "checkpoint"] { try tx.write("DELETE FROM sync_v1_\(table)") }
            try tx.write("DELETE FROM subagent_v2")
        }
        let head = Head(workspaceID: workspace, generation: UUID(), position: 0, revision: state.app.revision, floor: 0)
        try save(head)
        // Existing active tasks have a display baseline but no invented past events.
        for task in state.runs where task.status != .completed {
            let old = try summary(task.id)
            if old?.display.status == task.status && old?.display.attemptID == state.attemptID(for: task.id) { continue }
            guard let event = state.transition(task, previous: old?.display, workspace: workspace) else { continue }
            let summary = TaskSummary(display: event, step: old?.step ?? 0, checkpointStep: old?.checkpointStep,
                                      waits: old?.waits ?? (event.status == .waiting ? 1 : 0),
                                      checkpointDigest: old?.checkpointDigest, subagentAttempt: old?.subagentAttempt,
                                      teamDigest: old?.teamDigest)
            try tx.write("INSERT OR REPLACE INTO sync_v1_summary VALUES (?,?)",
                         [.id(task.id), .blob(try encoder.encode(summary))])
        }
    }

    func business(_ state: ServerState, previous: ServerState, workspace: UUID) throws {
        let base = try head()
        let revision = state.app.revision
        guard revision == base.revision + 1, base.workspaceID == workspace else {
            try start(state, workspace: workspace)
            return
        }
        var entry = JournalEntry(position: base.position + 1, previousRevision: base.revision, revision: revision)
        if state.publishedComponents(after: previous) { entry.componentChange = true }
        // A follow-up may be accepted without any phase change. Re-read
        // the authorized snapshot instead of journaling conversation text
        // or inventing a progress event just to push a UI update.
        entry.invalidate = state.context.followUpRevision == revision ||
            (state.context.replyRevision != revision && !state.canAdvanceHomeRevision(after: previous))
        // A reply patch cannot replace the earlier receipt in the other chat.
        // Preserve journal sequencing, and re-bootstrap both recipient views.
        if !entry.invalidate, state.handoffs != nil || previous.handoffs != nil {
            // Revocation may also cancel an unrelated ordinary reply in the
            // same transaction. That reply does not express lost navigation.
            let records = state.handoffs?.records ?? [:]
            let old = previous.handoffs?.records
            entry.invalidate = state.app.devices.map(\.id) != previous.app.devices.map(\.id) ||
                records.count != (old?.count ?? 0) || records.contains { key, record in
                guard let prior = old?[key], prior.status == record.status, prior.receipt == record.receipt else { return true }
                guard let id = record.receipt else { return false }
                return state.components.receipts[id]?["status"] != previous.components.receipts[id]?["status"]
            }
        }
        if previous.app.metrics.requests != state.app.metrics.requests { entry.metrics = state.app.metrics }
        // A progress-only transaction never reaches this path. Ordinary business
        // writes inspect only changed slots plus the newly accepted suffix.
        let changes = state.context.transitions
        let slots = changes?.revision == revision ? changes?.indices.sorted() ?? [] : []
        let firstNew = previous.runs.count
        guard firstNew <= state.runs.count else { throw StorageError("Run order changed.") }
        for index in slots.filter({ $0 < firstNew }) + Array(firstNew..<state.runs.count) {
            let task = state.runs[index]
            if index < firstNew {
                guard task.id == previous.runs[index].id else { throw StorageError("Run identity changed.") }
                guard task.status != previous.runs[index].status else { continue }
            } else if task.status.isTerminal {
                // Importing completed history creates no fictitious progress.
                entry.invalidate = true
                continue
            }
            if task.handoffID != nil { entry.invalidate = true }
            let prior = try summary(task.id)
            try transitionOperations(task, state: state, previous: prior)
            guard let event = state.transition(task, previous: prior?.display, workspace: workspace),
                  let chat = state.app.chats.first(where: { $0.id == event.chatID }) else {
                entry.invalidate = true
                continue
            }
            let step = event.phase == .started ? 0 : prior?.step ?? 0
            try append(event, to: &entry, step: step, checkpointStep: task.status.isTerminal ? nil : prior?.checkpointStep)
            let message = event.phase == .queued ? event.originMessageID : task.status == .completed ? task.id : nil
            entry.changes.append(.init(task: state.runSummary(task), chatID: chat.id, origin: event.originMessageID,
                                       messageID: message, title: nil, modelID: chat.modelID))
        }
        if let title = state.context.titleChange, title.revision == revision,
           let chat = state.app.chats.first(where: { $0.id == title.chatID }) {
            entry.changes.append(.init(task: nil, chatID: chat.id, origin: title.origin,
                                       messageID: nil, title: chat.title, modelID: chat.modelID))
        }
        try commit(entry, after: base)
    }
}

extension ServerState: WorkspaceLedger {
    func persist(after previous: (any WorkspaceLedger)?, in tx: StoreTransaction) throws {
        try validateComponentStorage(after: previous as? ServerState)
        guard let workspaceID else {
            if tx.upgradingWorkspace,
               try tx.number("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='sync_v1_head'") == 1,
               try tx.number("SELECT count(*) FROM sync_v1_head") != 0 {
                throw StorageError("Missing workspace identity for an existing journal.")
            }
            return
        }
        let ledger = TaskLedger(tx)
        guard let previous = previous as? ServerState, previous.workspaceID == workspaceID else {
            try ledger.start(self, workspace: workspaceID)
            return
        }
        try expireAccountBackup(after:previous,in:tx)
        if app.revision != previous.app.revision {
            try ledger.business(self, previous: previous, workspace: workspaceID)
        } else if publishedComponents(after: previous) {
            // A component can publish a local snapshot without editing a chat.
            // Use the existing durable cursor, including for a missed wakeup.
            let head = try ledger.head()
            var entry = JournalEntry(position: head.position + 1, previousRevision: head.revision, revision: head.revision)
            entry.componentChange = true
            try ledger.commit(entry, after: head)
        }
        if let call = context.teamCharge, call != previous.context.teamCharge,
           let record = context.calls[call], record.dispatchedAt != nil {
            try ledger.recordTeamDispatch(record, state: self)
        }
    }

    fileprivate func transition(_ task: Run, previous: TaskProgress?, workspace: UUID) -> TaskProgress? {
        let (origin, chat) = (task.inputMessageID, task.chatID)
        let phase: TaskPhase
        var reason: ProgressReason?
        switch task.status {
        case .queued: phase = previous == nil ? .queued : .resumed
        case .running: phase = .started
        case .waiting:
            phase = .waiting
            if let research = researchFailureReason(for: task) { reason = research }
            else if task.handoffID != nil && task.error == "componentUnknown" { reason = .deliveryUnknown }
            else if context.checkpointFailure == task.id { reason = .invalidCheckpoint }
            else if context.requests[task.id]?.needsNewApproval == true { reason = .approvalChanged }
            else if context.calls.values.contains(where: {
                $0.taskID == task.id && ($0.attemptID == attemptID(for: task.id) ||
                    context.requests[task.id]?.continuingTeam == true) &&
                    $0.dispatchedAt != nil && $0.receivedAt == nil
            }) { reason = .deliveryUnknown }
            else if task.error == ExecutionBudgetExceeded.notice { reason = .limit }
            else { reason = .interrupted }
        case .completed: phase = .completed
        case .failed: phase = .failed; reason = researchFailureReason(for: task) ?? .unavailable
        case .cancelled: phase = .cancelled; reason = .stopped
        default: return nil
        }
        let final = phase == .completed && context.finalCoverage?.task == task.id ? context.finalCoverage : nil
        if let final, final.missing > 0 { reason = .insufficientEvidence }
        // Stopping, revoking a device or losing the host after handoff does
        // not establish whether the approved operation took effect.
        if task.hostReview?.status == .unknown { reason = .deliveryUnknown }
        var progress = TaskProgress(workspaceID: workspace, taskID: task.id, chatID: chat, originMessageID: origin,
                            attemptID: task.status == .queued ? nil : attemptID(for: task.id),
                            sequence: (previous?.sequence ?? 0) + 1, status: task.status, phase: phase,
                            verified: final?.verified ?? previous?.verified ?? 0, missing: final?.missing ?? previous?.missing ?? 0,
                            reason: reason, date: task.updatedAt)
        // This closes the *attempt*. Only a separate, verified private
        // checkpoint can carry a continuing team into a new attempt.
        if task.status.isTerminal || task.status == .waiting, let workers = previous?.workers {
            progress.workers = workers.map { worker in
                var snapshot = worker
                snapshot.finish(.cancelled, at: task.updatedAt)
                return snapshot
            }
        }
        if task.status.isTerminal || task.status == .waiting, let children = previous?.subagents {
            progress.subagents = context.meteredChildren(children, task: task.id).map { child in
                var snapshot = child
                let sent = context.sentSubagent(task.id, attempt: previous?.attemptID, id: child.id, round: child.round)
                snapshot.finish(.cancelled, at: task.updatedAt, sentToCloud: sent)
                return snapshot
            }
        }
        if task.operationSeal != nil {
            if let change = context.operationChange, change.revision == app.revision, change.run == task.id {
                progress.operation = change.action
            } else {
                progress.operation = previous?.operation ?? context.requests[task.id]?.projectWork?.operations.first?.action
            }
        }
        return progress
    }
}
