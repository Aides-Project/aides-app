import AidesCore
import Foundation
import Vapor

struct ReviewReceipt: Codable, Sendable {
    let model: String
    let rules: Int
    let decision: OperationReviewResult.Decision
    let reason: OperationReviewResult.Reason
    let milliseconds: Int
}

extension ProjectAction {
    var retryableRead: Bool { self == .inspect || self == .verifyReport }
}

struct OperationEntry: Codable, Sendable {
    let operation: PlannedOperation
    let fingerprint: String
    let payloadDigest: String
    let payloadBytes: Int
    var status: OperationStatus
    var reason: String
    var attempt: UUID
    var expires: Date?
    var approver: UUID?
    var review: ReviewReceipt?
    var exitCode: Int32?
    var outputDigest: String?
    var outputBytes: Int?
    var artifact: FileIdentity?
    /// User goal at dispatch, not at receipt. A later correction does not
    /// change what ran. Nil for old receipts or work that was never sent.
    var goalSequence: Int?

    mutating func finish(_ status: OperationStatus, reason: String) {
        self.status = status
        self.reason = reason
        expires = nil
    }
}

/// One small private row per opt-in Run. Never reconstructed from progress
/// or from model output, even when a response to a mutation was lost.
struct OperationBook: Codable, Sendable {
    var format = 1
    let run: UUID
    let seal: String
    var attempts = 0
    var reservedSeconds = 0
    var entries = [OperationEntry]()

    init(run: UUID, seal: String) {
        self.run = run
        self.seal = seal
    }

    var completed: Int { entries.prefix { $0.status == .verified }.count }
    var current: OperationEntry? { entries.last.flatMap { $0.status == .verified ? nil : $0 } }

    func canStart(in plan: ProjectAuthority) -> Bool {
        attempts >= 0 && attempts < Int.max &&
            plan.acceptsUsage(attempts: attempts + 1, reservedSeconds: reservedSeconds)
    }

    mutating func set(_ entry: OperationEntry, in plan: ProjectAuthority) throws {
        try plan.validateFormat()
        let index = completed
        guard plan.operations.indices.contains(index), plan.operations[index] == entry.operation
        else { throw CheckpointError() }
        var seconds = reservedSeconds
        if entry.status == .dispatched {
            // Reserve the full execution envelope, even if no receipt returns.
            let cost = entry.operation.action == .validate ? 12 : 1
            guard seconds >= 0, seconds <= Int.max - cost else { throw CheckpointError() }
            seconds += cost
            guard plan.acceptsUsage(attempts: attempts, reservedSeconds: seconds) else { throw CheckpointError() }
        }
        // Only the two exact side effects in the sealed plan can seek
        // approval. A retry cannot add an action or re-arm a spent one.
        if entry.status == .pending && entry.operation.action.retryableRead { throw CheckpointError() }
        if let old = current {
            guard old.fingerprint == entry.fingerprint, old.payloadDigest == entry.payloadDigest else {
                throw CheckpointError()
            }
            switch (old.status, entry.status) {
            case (.pending, .approved), (.pending, .denied), (.approved, .dispatched),
                 (.dispatched, .verified), (.dispatched, .failed), (.dispatched, .unknown),
                 (.unknown, .verified):
                break
            case (.dispatched, .denied) where entry.reason == "steeredBeforeLaunch":
                break
            case (.dispatched, .dispatched) where entry.operation.action.retryableRead:
                break
            default: throw CheckpointError()
            }
            entries[index] = entry
            if entry.status != .dispatched { entries[index].goalSequence = old.goalSequence }
        } else {
            guard [.pending, .denied, .dispatched, .failed].contains(entry.status) else { throw CheckpointError() }
            entries.append(entry)
        }
        reservedSeconds = seconds
    }
}

extension TaskLedger {
    func initializeOperations(_ run: Run) throws {
        guard let seal = run.operationSeal else { return }
        let book = OperationBook(run: run.id, seal: seal)
        try tx.write("INSERT INTO operation_v1 VALUES (?,?)", [.id(run.id), .blob(try encoder.encode(book))])
    }

    func operations(_ run: Run, in state: ServerState) throws -> OperationBook {
        guard let plan = state.context.requests[run.id]?.projectWork,
              let row = try tx.rows("SELECT payload FROM operation_v1 WHERE task=?", [.id(run.id)]).first,
              row.count <= OperationLimits.maximumRecordBytes else { throw CheckpointError() }
        let book = try decoder.decode(OperationBook.self, from: row)
        guard book.format == 1, book.run == run.id, book.seal == run.operationSeal,
              book.seal == (try TaskBasis.fingerprint(plan)), book.entries.count <= plan.operations.count,
              book.entries.count <= book.completed + 1,
              plan.acceptsUsage(attempts: book.attempts, reservedSeconds: book.reservedSeconds),
              book.entries.map(\.operation) == Array(plan.operations.prefix(book.entries.count)),
              book.entries.allSatisfy({ OperationReviewRules.validDigest($0.fingerprint) &&
                  OperationReviewRules.validDigest($0.payloadDigest) }) else { throw CheckpointError() }
        return book
    }

    func saveOperations(_ book: OperationBook) throws {
        let data = try encoder.encode(book)
        guard data.count <= OperationLimits.maximumRecordBytes else { throw CheckpointError() }
        try tx.write("UPDATE operation_v1 SET payload=? WHERE task=?", [.blob(data), .id(book.run)])
    }

    func transitionOperations(_ run: Run, state: ServerState, previous: TaskSummary?) throws {
        guard run.operationSeal != nil else { return }
        if previous == nil, run.status == .queued { return try initializeOperations(run) }
        var book = try operations(run, in: state)
        guard let request = state.context.requests[run.id], let plan = request.projectWork else { throw CheckpointError() }
        let narrowed = plan.operations.indices.contains(book.completed) &&
            request.steering.blocks(plan.operations[book.completed].action)
        // Withdraw an unspent approval, without manufacturing a completed
        // operation or losing an uncertain dispatch that needs reconciliation.
        if narrowed, var current = book.current, current.status == .pending || current.status == .approved {
            current.finish(.denied, reason: "steeredBeforeLaunch")
            book.entries[book.entries.count - 1] = current
        }
        switch run.status {
        case .running:
            guard book.canStart(in: plan) else { throw CheckpointError() }
            book.attempts += 1
        case .failed, .cancelled:
            if var current = book.current {
                if current.status == .pending || current.status == .approved {
                    current.finish(.denied, reason: "denied")
                } else if current.status == .dispatched {
                    current.finish(.unknown, reason: "unknown")
                }
                book.entries[book.entries.count - 1] = current
            }
        case .completed:
            guard book.completed == plan.operations.count ||
                    (narrowed && (book.current == nil || book.current?.reason == "steeredBeforeLaunch")) else {
                throw CheckpointError()
            }
        case .queued:
            guard book.current?.status != .pending, book.canStart(in: plan) else {
                throw Abort(.conflict, reason: "Resolve this operation before continuing.")
            }
            if !narrowed { return }
        default: return
        }
        try saveOperations(book)
    }
}

extension StateStore where State == ServerState {
    func operationBook(_ claim: ClaimedReply) throws -> OperationBook {
        try inspect { state, tx in
            _ = try claim.index(in: state)
            return try TaskLedger(tx).operations(claim.run, in: state)
        }
    }
}
