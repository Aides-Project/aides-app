import AidesCore
import Foundation

/// Private and versioned. Opaque handles are attempt-local.
struct TaskCheckpoint: Codable, Sendable {
    static let legacyByteLimit = 65_536
    let format: Int
    let workspace: UUID
    let task: UUID
    let origin: UUID
    let attempt: UUID
    let step: Int
    let model: UUID?
    var evidence: VerifiedEvidence?
    var operationSeal: String?
    var decision: AgentLoop?
    var accounted: Int?
    var device: UUID?
    var continuation: Continuation?

    // Transaction input only. The independent assignment ledger commits its
    // own projection, never a serialized job in the evidence checkpoint.
    var teamJobs: [SubagentJob]?
    // Seal the goal actually presented to this planner. A newer amendment
    // may have arrived after validation but before the checkpoint commits.
    // Only the existing Continuation proof is persisted.
    var plannedSequence: Int?
    private enum CodingKeys: String, CodingKey {
        case format, workspace, task, origin, attempt, step, model
        case evidence, operationSeal, decision, accounted, device, continuation
    }

    /// Locations in the sealed plan and operation book, never their contents
    /// or an approval. Earlier hosts wrote checkpoints without this binding.
    struct Continuation: Codable, Equatable, Sendable {
        let goalSequence: Int
        let goalDigest: String
        let executionDevice: UUID?
        let verified: [UUID]
        let remaining: [UUID]
        let receiptDigest: String?
        let reconcile: String?

        init(_ pin: ContextRequest, in state: ServerState, book: OperationBook?, through: Int? = nil) throws {
            guard let basis = pin.basis else { throw CheckpointError() }
            let steering = pin.steering
            if through != nil { try steering.validateDevices(in: state) }
            let sequence = through ?? steering.sequence
            let prior = steering.entries.prefix { $0.sequence <= sequence }
            guard (prior.last?.sequence ?? 0) == sequence else { throw CheckpointError() }
            goalSequence = sequence
            goalDigest = prior.isEmpty ? basis.originDigest :
                try TaskBasis.fingerprint([basis.originDigest, TaskBasis.fingerprint(Array(prior))])

            // The lookup decision and evidence already bind unresolved reads.
            // Project operations additionally have a private receipt ledger.
            if let plan = pin.projectWork {
                guard let book, let grant = state.checkFolders?[plan.project] else { throw CheckpointError() }
                executionDevice = grant.grantor
                let prefix = book.entries.prefix(book.completed)
                verified = prefix.map { $0.operation.id }
                remaining = plan.operations.dropFirst(prefix.count).map(\.id)
                receiptDigest = try TaskBasis.fingerprint(Array(prefix))
                // Pending reviews may become approved between steps. A sent
                // effect must instead be reconciled against its original ID.
                if let sent = book.current, !sent.operation.action.retryableRead,
                   sent.status == .dispatched || sent.status == .unknown {
                    reconcile = try TaskBasis.fingerprint([sent.fingerprint, sent.payloadDigest,
                                                           TaskBasis.fingerprint(sent.goalSequence)])
                } else { reconcile = nil }
            } else {
                executionDevice = pin.deviceTurn?.host ?? (basis.defaultTools ? basis.hostToolOffer?.host : nil)
                verified = []
                remaining = []
                receiptDigest = nil
                reconcile = nil
            }
        }
    }

    init(claim: ClaimedReply, step: Int) {
        operationSeal = claim.run.operationSeal
        format = operationSeal == nil ? 1 : 2
        workspace = claim.owner.workspaceID
        task = claim.run.id
        origin = claim.origin
        attempt = claim.owner.attemptID
        self.step = step
        model = claim.run.modelID
    }

    func validate(_ claim: ClaimedReply, step: Int) throws {
        guard format == (claim.run.operationSeal == nil ? 1 : 2), operationSeal == claim.run.operationSeal,
              workspace == claim.owner.workspaceID, task == claim.run.id, model == claim.run.modelID,
              origin == claim.origin, self.step == step, step > 0 else { throw CheckpointError() }
    }
}

struct CheckpointError: Error {}

extension TaskLedger {
    /// Cross-check the saved prefix at both resume admission and execution.
    /// Later amendments remain in the live request and are rechecked there.
    func resumeCheckpoint(_ claim: ClaimedReply, in state: ServerState) throws -> TaskCheckpoint? {
        let pin = state.context.requests[claim.run.id]
        let saved = try checkpoint(claim, continuing: pin?.permitsContinuedPlanning == true)
        guard let point = saved?.continuation else { return saved }
        guard let pin else { throw CheckpointError() }
        let book = try pin.projectWork.map { _ in try operations(claim.run, in: state) }
        guard try point == TaskCheckpoint.Continuation(pin, in: state, book: book, through: point.goalSequence)
        else { throw CheckpointError() }
        return saved
    }

    func checkpoint(_ claim: ClaimedReply, continuing: Bool = false) throws -> TaskCheckpoint? {
        let record = try summary(claim.run.id)
        let step = record?.checkpointStep
        let bytes = try tx.rows("SELECT payload FROM sync_v1_checkpoint WHERE task=?", [.id(claim.run.id)]).first
        if step == nil && bytes == nil { return nil }
        // The private digest must match the entire committed payload before
        // decoding. Never truncate a proof to fit a prior contract's limit.
        guard let step, let bytes, continuing || bytes.count <= TaskCheckpoint.legacyByteLimit,
              record?.checkpointDigest == LocalImport.digest(bytes),
              let checkpoint = try? decoder.decode(TaskCheckpoint.self, from: bytes) else { throw CheckpointError() }
        try checkpoint.validate(claim, step: step)
        return checkpoint
    }
}

extension StateStore where State == ServerState {
    func recordProgress(_ claim: ClaimedReply, stepID: UUID, expectedStep: Int, phase: TaskPhase,
                        verified: Int = 0, missing: Int = 0, reason: ProgressReason? = nil,
                        checkpoint: TaskCheckpoint? = nil, now: Date = .now,
                        operation: OperationEntry? = nil, workers: [AnalysisWorkerProgress]? = nil,
                        continuingSubagent: UUID? = nil,
                        check: @Sendable (ServerState) throws -> Void = { _ in }) throws -> TaskProgress {
        try auxiliary { state, tx in
            try Task.checkCancellation()
            let task = state.runs[try claim.index(in: state)]
            let id = task.id
            guard task.chatID == claim.chatID, task.inputMessageID == claim.origin,
                  let pin = state.context.requests[id], pin.taskID == id, pin.origin == claim.origin,
                  let chat = state.app.chats.first(where: { $0.id == claim.chatID && $0.archivedAt == nil }),
                  pin.accepts(try state.resolve(chat)), pin.needsNewApproval != true,
                  let model = state.replyProfile(for: task),
                  let basis = pin.basis, basis.target == .init(model), task.approvedCloud == basis.approvedCloud,
                  pin.connectionID == state.app.cloudConnection(for: model)?.id,
                  pin.credentialRevision == state.app.cloudConnection(for: model)?.credentialRevision,
                  pin.reviewModelID == state.app.settings.reviewModelID,
                  task.cloudPreferenceRevision == basis.cloudPreferenceRevision,
                  pin.acceptsPreferenceRevision(state.app.settings.preferenceRevision),
                  state.app.canUse(model, interactively: true) else {
                throw ApprovalExpired(StorageError("Task authorization changed. Review the selected sources and resend."))
            }
            try state.requirePairedDevice(pin.deviceID)
            try check(state)
            let ledger = TaskLedger(tx)
            guard let previous = try ledger.summary(id), previous.display.status == .running,
                  previous.display.attemptID == claim.owner.attemptID else { throw ObsoleteAttempt() }
            if let row = try tx.rows("SELECT payload FROM sync_v1_events WHERE task=? AND transition=?",
                                     [.id(id), .id(stepID)]).first {
                let event = try ledger.decoder.decode(TaskProgress.self, from: row)
                guard event.attemptID == claim.owner.attemptID else { throw ObsoleteAttempt() }
                return event
            }
            guard expectedStep == previous.step, expectedStep >= 0, expectedStep < Int.max,
                  previous.display.sequence < Int.max, verified >= 0, missing >= 0,
                  [.searching, .verified, .adjusted, .gap, .ready].contains(phase),
                  pin.permitsContinuedPlanning || (expectedStep < 128 && verified <= 1024 && missing <= 1024)
            else { throw ObsoleteAttempt() }
            let step = expectedStep + 1
            var progressBook: OperationBook?
            if var operation {
                guard let plan = pin.projectWork, checkpoint?.format == 2, operation.attempt == claim.owner.attemptID,
                      let model = state.app.models.first(where: { $0.id == task.modelID }) else { throw CheckpointError() }
                try claim.validate(in: state, model: model)
                var book = try ledger.operations(task, in: state)
                if operation.status == .dispatched { operation.goalSequence = pin.steering.sequence }
                try book.set(operation, in: plan)
                try ledger.saveOperations(book)
                progressBook = book
            }
            var checkpointDigest: String?
            if var checkpoint {
                checkpoint.teamJobs = nil
                try checkpoint.validate(claim, step: step)
                if progressBook == nil, pin.projectWork != nil {
                    progressBook = try ledger.operations(task, in: state)
                }
                checkpoint.continuation = try .init(pin, in: state, book: progressBook,
                                                    through: checkpoint.plannedSequence)
                let bytes = try ledger.encoder.encode(checkpoint)
                guard checkpoint.attempt == claim.owner.attemptID, Int32(exactly: bytes.count) != nil,
                      pin.permitsContinuedPlanning || bytes.count <= TaskCheckpoint.legacyByteLimit
                else { throw CheckpointError() }
                try tx.write("INSERT OR REPLACE INTO sync_v1_checkpoint VALUES (?,?)", [.id(id), .blob(bytes)])
                checkpointDigest = LocalImport.digest(bytes)
            }
            let head = try ledger.head()
            var entry = JournalEntry(position: head.position + 1, previousRevision: head.revision, revision: head.revision)
            var event = TaskProgress(workspaceID: head.workspaceID, taskID: id, chatID: claim.chatID,
                originMessageID: claim.origin, attemptID: claim.owner.attemptID, sequence: previous.display.sequence + 1,
                status: .running, phase: phase, stepID: stepID, verified: verified, missing: missing, reason: reason, date: now)
            event.operation = operation?.operation.action
            if let children = previous.display.subagents {
                guard workers == nil, operation == nil, previous.subagentAttempt == claim.owner.attemptID,
                      SubagentProgress.valid(children, status: .running) else { throw ObsoleteAttempt() }
                if let id = continuingSubagent {
                    guard pin.steering.sequence == 0, pin.pendingQuestion == nil else { throw SteeringChanged() }
                    guard pin.permitsSubagents, checkpoint != nil else { throw ObsoleteAttempt() }
                    // Losing a race to stop must roll back both the checkpoint
                    // and the next round in the same transaction.
                    event.subagents = try SubagentEvent.nextPage(id).advancing(children, at: now, continuing: pin.continuingTeam)
                } else { event.subagents = children }
                if let rows = event.subagents { event.subagents = state.context.meteredChildren(rows, task: id) }
            } else if continuingSubagent != nil { throw ObsoleteAttempt() }
            if let workers {
                // A verified project operation may precede delegation. The
                // attempt and monotonic step were checked above. Only the
                // first all-queued snapshot can introduce worker identities.
                guard let selection = pin.selection, let ids = selection.analysisDocuments,
                      selection.acceptsAnalysis(local: model.kind.isLocal), workers.count == ids.count,
                      operation == nil, checkpoint == nil,
                      AnalysisWorkerProgress.advances(workers, from: previous.display.workers, phase: phase)
                else { throw ObsoleteAttempt() }
                event.workers = workers
            } else if let previous = previous.display.workers {
                guard previous.allSatisfy(\.isFinished) else { throw ObsoleteAttempt() }
                event.workers = previous
            }
            let teamDigest = try ledger.saveTeamJobs(checkpoint?.teamJobs, event: event, state: state)
            try ledger.append(event, to: &entry, step: step, checkpointStep: checkpoint?.step ?? previous.checkpointStep,
                              teamDigest: teamDigest, checkpointDigest: checkpointDigest)
            try ledger.commit(entry, after: head)
            return event
        }
    }
}
