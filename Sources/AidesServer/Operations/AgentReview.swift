import AidesCore
import Foundation
import Vapor

extension ServerState {
    func componentReview(_ id: UUID, device: UUID) throws -> (UUID, CJ) {
        try requirePairedDevice(device)
        guard let run = runs.first(where: { $0.id == id && $0.status == .waiting && $0.error == "componentApproval" }),
              let request = context.requests[id], request.projectWork == nil,
              let model = app.models.first(where: { $0.id == request.modelID }),
              let (key, row) = agentReceipts(id).first(where: { $0.1["status"] == .string("waiting") }),
              row["device"]?.uuid == request.deviceID, row["approved"] == nil, row["attempt"]?.uuid == request.attemptID,
              let payload = row["payload"], row["digest"]?.text == (try TaskBasis.fingerprint(payload)),
              let bindingID = row["binding"]?.uuid else { throw Abort(.conflict) }
        try validateRequest(run, model: model)
        if let record = handoff(forTargetTask: id), case .pauseRule = record.proposal.action {
            return (key, try RuleHandoff.review(record, row: row, in: self))
        }
        let binding = try activeBinding(bindingID)
        let op = try Policy().agentAction(request, binding: binding, payload: payload, id: key, in: self)
        try checkComponentSteering(request, operation: op)
        if let record = handoff(forTargetTask: id), case .rename = record.proposal.action {
            return (key, try FileHandoff.review(record, row: row, in: self))
        }
        return (key, row)
    }

    mutating func finishAgentReceipts(_ taskID: UUID) {
        context.gitPreviews[taskID] = nil
        context.fileHandoffPreviews[taskID] = nil
        for (id, row) in agentReceipts(taskID) {
            // Only this expiring native result may outlive successful inference.
            if context.appleReviews[id]?.fields["map"] == nil ||
                runs.first(where: { $0.id == taskID })?.status != .completed {
                context.appleReviews[id] = nil
            }
            if row["status"] == .string("excerpt") { components.receipts[id] = nil; continue }
            var fields = row.objectValue ?? [:]
            if row["status"] == .string("waiting") { fields["status"] = .string("denied") }
            if row["status"] == .string("dispatching") { fields["status"] = .string("unknown") }
            for name in ["evidence", "payload", "review", "summary", "approved"] { fields[name] = nil }
            components.receipts[id] = row["mail"] == .bool(true) ? MailTurn.durableReceipt(fields) : .object(fields)
        }
    }
}

extension AidesService {
    func decideComponent(_ id: UUID, input: OperationDecision, device: UUID) async throws -> AppState {
        try await store.checkedUpdate(check: { state, transaction in
            guard let summary = try TaskLedger(transaction).summary(id)?.display, summary.status == .waiting,
                  summary.workspaceID == state.workspaceID, summary.sequence == input.sequence,
                  summary.attemptID == state.context.requests[id]?.attemptID else { throw Abort(.conflict) }
        }) { next in
            let (key, row) = try next.componentReview(id, device: device)
            guard input.id == key, row["digest"]?.text == input.fingerprint,
                  let index = next.runs.firstIndex(where: { $0.id == id }),
                  let time = row["timestamp"]?.intValue, Date().timeIntervalSince1970 < Double(time) + 300,
                  var fields = next.components.receipts[key]?.objectValue else { throw Abort(.conflict) }
            // Only annotate the durable row, never copy a private mail review into it.
            fields["approver"] = .id(device)
            fields["decisionTime"] = .int(Int(Date().timeIntervalSince1970 * 1000))
            fields["approved"] = .bool(input.approve)
            next.components.receipts[key] = .object(fields)
            if input.approve {
                guard ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1" else { throw Abort(.conflict) }
                next.transitionRun(at: index, to: .queued)
                next.runs[index].error = nil
                next.runs[index].updatedAt = .now
                next.context.replyRevision = next.app.revision + 1
                next.revise()
            } else {
                _ = try next.cancelReply(id)
            }
            return next.chatState(for: device)
        }
    }
}
