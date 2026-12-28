import AidesCore
import Foundation
import Vapor

struct ApprovalWait: Error {}
struct OperationStopped: Error {}
struct UnconfirmedEffect: Error {}

extension Run {
    // Private reason. RunSummary continues to suppress raw failures.
    static let projectReplyOutputLimit = "projectReplyOutputLimit"
}

extension StateStore where State == ServerState {
    /// The private pending operation and public wait enter the same commit.
    /// Neither a paused inference nor an approval dialog owns the serial slot.
    func pause(_ claim: ClaimedReply, entry: OperationEntry, model: ModelProfile) throws {
        try checkedUpdate(check: { state, tx in
            try claim.validate(in: state, model: model)
            guard let plan = state.context.requests[claim.run.id]?.projectWork,
                  entry.attempt == claim.owner.attemptID, entry.status == .pending || entry.status == .denied ||
                    entry.status == .unknown || entry.status == .failed else { throw ObsoleteAttempt() }
            if entry.status == .pending || entry.status == .denied {
                try state.checkSteering(claim.run.id, before: entry.operation.action)
            }
            let ledger = TaskLedger(tx)
            var book = try ledger.operations(claim.run, in: state)
            try book.set(entry, in: plan)
            try ledger.saveOperations(book)
        }) { state in
            let terminal = entry.status == .failed || (entry.status == .denied && entry.reason != "requiresMacIsolation")
            try state.stopReply(claim, status: terminal ? .failed : .waiting, reason: entry.reason)
            state.context.operationChange = (state.app.revision, claim.run.id, entry.operation.action)
        }
    }
}

extension AidesService {
    func operationDetails(_ id: UUID, device: UUID, summaryOnly: Bool = false,
                          explicitReview: Bool = true, mapVersion: Int? = nil) async throws -> OperationDetails {
        try await store.inspect { state, tx in
            try state.requirePairedDevice(device)
            guard let run = state.runs.first(where: { $0.id == id }) else { throw Abort(.notFound) }
            let ledger = TaskLedger(tx)
            let event = try ledger.summary(id)?.display
            let sequence = event?.sequence
            func details(_ row: CJ?, review: CJ? = nil) -> OperationDetails {
                var result = OperationDetails(entries: [], sequence: sequence, componentReview: summaryOnly ? nil : review)
                result.originDevice = row?["device"]?.uuid ?? state.context.requests[id]?.deviceID
                result.executionDevice = row?["executionDevice"]?.uuid
                result.approver = row?["approver"]?.uuid
                result.serviceApprover = row?["serviceApprovers"]?.list.last?.uuid
                result.decisionStatus = row?["approved"] == .bool(true) ? "approved" : row?["status"]?.text
                return result
            }
            if run.error == "componentUnknown" && !run.status.isTerminal {
                guard let (key, row) = state.agentReceipts(id).first(where: { $0.1["status"] == .string("unknown") }),
                      row["device"]?.uuid != nil else { throw Abort(.forbidden) }
                return details(row, review: .object(["status":.string("unknown"),"operationID":.id(key)]))
            }
            if run.error == "componentApproval" && run.status == .waiting {
                let (_, row) = try state.componentReview(id, device: device)
                if !explicitReview && row["device"]?.uuid != device { return details(row) }
                let review = CJ.object((row.objectValue ?? [:]).filter {
                    ["operationID", "digest", "summary", "review", "timestamp"].contains($0.key)
                })
                var result = details(row, review: review)
                if explicitReview && !summaryOnly {
                    result.homeEvent = state.homeEventReference(run, sequence: sequence, for: device)
                }
                return result
            }
            guard let pin = state.context.requests[id], let plan = pin.projectWork else {
                let last = state.agentReceipts(id).map(\.1).filter { $0["status"] != .string("excerpt") }.max {
                    ($0["decisionTime"]?.intValue ?? 0) < ($1["decisionTime"]?.intValue ?? 0)
                }
                var response = details(last)
                if explicitReview, !summaryOnly, mapVersion == 1 {
                    response.mapCard = state.mapCard(task:id,device:device)
                }
                return response
            }
            let grant: ProjectGrant
            do { grant = try Policy().current(pin, in: state) }
            catch { throw Abort(.forbidden, reason: "Project access changed. Cancel and send a new request.") }
            guard let event, event.workspaceID == state.workspaceID, event.taskID == run.id,
                  event.chatID == run.chatID, event.originMessageID == run.inputMessageID,
                  event.status == run.status, pin.taskID == id, pin.origin == run.inputMessageID,
                  pin.scope.chatID == run.chatID else { throw CheckpointError() }
            let book = try ledger.operations(run, in: state)
            // The ledger verified that the receipts form a prefix of the sealed
            // plan. Preserve absent entries as such, including after a denial.
            let steps = plan.operations.enumerated().map { index, op in
                let receipt = book.entries.indices.contains(index) ? book.entries[index] : nil
                return OperationPlan.Step(id: op.id, action: op.action, status: receipt?.status,
                                          exitCode: receipt?.exitCode)
            }
            func projectDetails(_ entries: [OperationDetail]) -> OperationDetails {
                var result = OperationDetails(entries: entries, sequence: sequence)
                result.plan = OperationPlan(event: event, steps: steps)
                // Only the authorized operation page can say which receipts
                // survived. A verified check may still have a nonzero exit.
                if run.status == .failed, run.error == Run.projectReplyOutputLimit, run.editSeal == nil,
                   !steps.isEmpty, book.completed == steps.count {
                    result.plan?.finalReplyLimited = true
                }
                result.originDevice = pin.deviceID
                result.executionDevice = pin.deviceTurn?.host
                result.approver = book.entries.last?.approver
                result.decisionStatus = book.entries.last?.status.rawValue
                return result
            }
            if summaryOnly || (!explicitReview && pin.deviceID != device) { return projectDetails([]) }
            let entries = try book.entries.map { entry -> OperationDetail in
                let action = entry.operation.action
                let target = try entry.operation.target(in: plan)
                var changes: String?
                if action == .createReport, entry.status == .pending {
                    let bytes = try OperationGateway.report(plan: plan, book: book, script: grant.digest)
                    guard LocalImport.digest(bytes) == entry.payloadDigest else { throw CheckpointError() }
                    changes = String(decoding: bytes, as: UTF8.self)
                }
                return OperationDetail(id: entry.operation.id, action: action, target: target,
                    environment: entry.operation.environment, status: entry.status, fingerprint: entry.fingerprint,
                    expires: entry.expires, reason: entry.reason, exitCode: entry.exitCode, sequence: sequence ?? 0,
                    deviceName: ProcessInfo.processInfo.hostName, scriptDigest: grant.digest,
                    payloadBytes: entry.payloadBytes, changes: changes)
            }
            return projectDetails(entries)
        }
    }

    func decide(_ id: UUID, input: OperationDecision, device: UUID) async throws -> AppState {
        if await store.snapshot().runs.contains(where: { $0.id == id && $0.error == "componentApproval" }) {
            return try await decideComponent(id, input: input, device: device)
        }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
        let (state, book) = try await store.inspect { state, tx -> (ServerState, OperationBook) in
            try state.requirePairedDevice(device)
            guard let run = state.runs.first(where: { $0.id == id && $0.status == .waiting }) else {
                throw Abort(.conflict)
            }
            return try (state, TaskLedger(tx).operations(run, in: state))
        }
        guard let pin = state.context.requests[id], let pending = book.current,
              pending.status == .pending, pending.operation.id == input.id,
              pending.fingerprint == input.fingerprint else { throw Abort(.conflict) }
        if input.approve {
            do {
                let exact = try gateway.proposal(pending.operation, pin: pin, book: book, state: state,
                                                 checkingApproval: device)
                guard exact.fingerprint == pending.fingerprint, exact.rule != .blocked else { throw CheckpointError() }
            } catch { throw Abort(.conflict, reason: "The operation changed. Review and send a new request.") }
        }
        return try await store.checkedUpdate(check: { current, tx in
            try current.requirePairedDevice(device)
            let ledger = TaskLedger(tx)
            guard let summary = try ledger.summary(id)?.display, summary.status == .waiting,
                  summary.workspaceID == current.workspaceID, summary.sequence == input.sequence,
                  summary.attemptID == pending.attempt, summary.originMessageID == pin.origin,
                  let run = current.runs.first(where: { $0.id == id && $0.status == .waiting }),
                  let live = current.context.requests[id], live.attemptID == pending.attempt,
                  let plan = live.projectWork, plan == pin.projectWork,
                  !live.steering.blocks(pending.operation.action) else { throw Abort(.conflict) }
            try live.steering.validateDevices(in: current)
            var saved = try ledger.operations(run, in: current)
            guard var entry = saved.current, entry.status == .pending, entry.operation.id == input.id,
                  entry.fingerprint == input.fingerprint else { throw Abort(.conflict) }
            if input.approve {
                guard ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1",
                      let expiry = entry.expires, expiry > Date(), saved.attempts < OperationLimits.attempts,
                      let model = current.app.models.first(where: { $0.id == live.modelID }),
                      current.app.canUse(model, interactively: true), live.needsNewApproval != true,
                      (try? current.validateRequest(run, model: model)) != nil else { throw Abort(.conflict) }
                entry.status = .approved
                entry.reason = "approved"
            } else {
                entry.finish(.denied, reason: "denied")
            }
            entry.approver = device
            try saved.set(entry, in: plan)
            try ledger.saveOperations(saved)
        }) { next in
            guard let i = next.runs.firstIndex(where: { $0.id == id && $0.status == .waiting }) else {
                throw Abort(.conflict)
            }
            if input.approve {
                next.transitionRun(at: i, to: .queued)
                next.runs[i].error = nil
                next.runs[i].updatedAt = .now
                next.context.replyRevision = next.app.revision + 1
                next.revise()
            } else {
                _ = try next.cancelReply(id)
            }
            return next.chatState(for: device)
        }
    }
}
