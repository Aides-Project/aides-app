import AidesCore
import Foundation

/// Private, versioned and bounded. Opaque handles are attempt-local.
struct TaskCheckpoint: Codable, Sendable {
    let format: Int
    let workspace: UUID
    let task: UUID
    let origin: UUID
    let attempt: UUID
    let step: Int
    let model: UUID?
    var evidence: VerifiedEvidence?
    var decision: ReadOnlyLoop?
    var accounted: Int?
    var device: UUID?

    init(claim: ClaimedReply, step: Int) {
        format = 1
        workspace = claim.owner.workspaceID
        task = claim.work.id
        origin = claim.origin
        attempt = claim.owner.attemptID
        self.step = step
        model = claim.work.modelID
    }

    func validate(_ claim: ClaimedReply, step: Int) throws {
        guard format == 1, workspace == claim.owner.workspaceID, task == claim.work.id, model == claim.work.modelID,
              origin == claim.origin, self.step == step, step > 0 else { throw CheckpointError() }
    }
}

struct CheckpointError: Error {}

extension TaskLedger {
    func checkpoint(_ claim: ClaimedReply) throws -> TaskCheckpoint? {
        let record = try summary(claim.work.id)
        let step = record?.checkpointStep
        let bytes = try tx.rows("SELECT payload FROM sync_v1_checkpoint WHERE task=?", [.id(claim.work.id)]).first
        if step == nil && bytes == nil { return nil }
        guard let step, let bytes, bytes.count <= 65_536, record?.checkpointDigest == LocalImport.digest(bytes),
              let checkpoint = try? decoder.decode(TaskCheckpoint.self, from: bytes) else { throw CheckpointError() }
        try checkpoint.validate(claim, step: step)
        return checkpoint
    }
}

extension StateStore where State == ServerState {
    func recordProgress(_ claim: ClaimedReply, stepID: UUID, expectedStep: Int, phase: TaskPhase,
                        verified: Int = 0, missing: Int = 0, reason: ProgressReason? = nil,
                        checkpoint: TaskCheckpoint? = nil, now: Date = .now,
                        check: @Sendable (ServerState) throws -> Void = { _ in }) throws -> TaskProgress {
        try auxiliary { state, tx in
            try Task.checkCancellation()
            let task = state.app.tasks[try claim.index(in: state)]
            let id = task.id
            guard task.chatID == claim.chatID, state.replyMessages[id] == claim.origin,
                  let pin = state.context.requests[id], pin.taskID == id, pin.origin == claim.origin,
                  let chat = state.app.chats.first(where: { $0.id == claim.chatID && $0.archivedAt == nil }),
                  pin.accepts(try state.resolve(chat)), pin.needsNewApproval != true,
                  let model = state.app.models.first(where: { $0.id == task.modelID }),
                  let basis = pin.basis, basis.target == .init(model), task.approvedCloud == basis.approvedCloud,
                  pin.connectionID == state.app.cloudConnection(for: model)?.id,
                  pin.credentialRevision == state.app.cloudConnection(for: model)?.credentialRevision,
                  pin.reviewModelID == state.app.settings.reviewModelID,
                  (!model.kind.isLocal && task.cloudPreferenceRevision == nil) ||
                    pin.preferenceRevision == state.app.settings.preferenceRevision,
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
            guard expectedStep == previous.step, (0..<128).contains(expectedStep),
                  [.searching, .verified, .adjusted, .gap, .ready].contains(phase),
                  (0...1024).contains(verified), (0...1024).contains(missing) else { throw ObsoleteAttempt() }
            let step = expectedStep + 1
            if let checkpoint {
                try checkpoint.validate(claim, step: step)
                let bytes = try ledger.encoder.encode(checkpoint)
                guard checkpoint.attempt == claim.owner.attemptID, bytes.count <= 65_536 else { throw CheckpointError() }
                try tx.write("INSERT OR REPLACE INTO sync_v1_checkpoint VALUES (?,?)", [.id(id), .blob(bytes)])
            }
            let head = try ledger.head()
            var entry = JournalEntry(position: head.position + 1, previousRevision: head.revision, revision: head.revision)
            let event = TaskProgress(workspaceID: head.workspaceID, taskID: id, chatID: claim.chatID,
                originMessageID: claim.origin, attemptID: claim.owner.attemptID, sequence: previous.display.sequence + 1,
                status: .running, phase: phase, stepID: stepID, verified: verified, missing: missing, reason: reason, date: now)
            try ledger.append(event, to: &entry, step: step, checkpointStep: checkpoint?.step ?? previous.checkpointStep)
            try ledger.commit(entry, after: head)
            return event
        }
    }
}
