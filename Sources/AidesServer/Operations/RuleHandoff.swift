import AidesCore
import Foundation

/// A host configuration edit. No automation event, model tool, or connector
/// invocation can initiate this change. The owner chat supplies one decision.
enum RuleHandoff {
    private struct Pause {
        let rule: AutomationRule
        let edit: CJ
        let id: UUID
        let stamp: String

        init(_ record: AreaHandoffRecord, request: ContextRequest, in state: ServerState) throws {
            let source = record.proposal.source
            guard record.proposal.action == .pauseRule, source.kind == .rule,
                  request.handoffDigest == (try record.digest()), request.projectWork == nil,
                  request.taskID == record.targetTaskID, request.scope.projectID == nil,
                  request.scope.revision == state.contextRevision, request.scope.revision < Int.max,
                  let raw = state.components.rules[source.id] else { throw ComponentAdapterError.denied }
            let live = try state.automation(raw)
            guard live.workspace == record.workspaceID, live.area == record.targetAreaID,
                  live.id == source.id, live.version == source.version, live.version < Int.max,
                  live.enabled, live.status != .revoked, live.binding == source.binding,
                  let generation = source.generation, let basis = request.basis,
                  basis.componentEpoch == state.components.areaEpochs?[live.area],
                  let settings = state.components.settings[live.binding],
                  let binding = state.bindings?.first(where: { $0.id == live.binding }),
                  binding.generation == generation, binding.projects.isEmpty,
                  basis.operationGrants?[live.binding.uuidString] == (try state.agentGrant(binding, settings))
            else { throw ComponentAdapterError.denied }
            try live.validate(state)
            rule = live
            edit = .object(["action": .string("pauseRule"), "enabled": .bool(false),
                            "workspaceID": .id(live.workspace), "revision": .int(request.scope.revision),
                            "rule": .id(live.id), "ruleVersion": .int(live.version)])
            stamp = try TaskBasis.fingerprint([record.digest(), state.actionStamp(request), TaskBasis.fingerprint(edit)])
            id = try OperationGateway.operationID(stamp)
        }

        func pending(_ request: ContextRequest, attempt: UUID, issued: Int, in state: ServerState) throws -> CJ {
            let payload = CJ.object(["edit": edit, "stamp": .string(stamp), "issued": .int(issued),
                                     "attempt": .id(attempt)])
            var fields: [String: CJ] = [
                "device": .id(request.deviceID), "area": .id(rule.area), "binding": .id(rule.binding),
                "operation": .string("pauseRule"), "operationID": .id(id), "source": .string("agent"),
                "status": .string("waiting"), "timestamp": .int(issued), "task": .id(request.taskID),
                "attempt": .id(attempt), "payload": payload, "digest": .string(try TaskBasis.fingerprint(payload))
            ]
            fields["executionDevice"] = state.devices?.host.map(CJ.id)
            return .object(fields)
        }

        func check(_ row: CJ, record: AreaHandoffRecord, request: ContextRequest, in state: ServerState) throws {
            guard record.receipt == id, state.components.receipts[id] == row,
                  state.agentReceipts(request.taskID).count == 1,
                  let time = row["timestamp"]?.intValue, let attempt = row["attempt"]?.uuid,
                  let required = try pending(request, attempt: attempt, issued: time, in: state).objectValue,
                  required.allSatisfy({ row[$0.key] == $0.value }) else { throw ComponentAdapterError.denied }
        }
    }

    /// Reconstruct private review text only for the authenticated target review.
    /// No names, settings, rule input, or previous results enter the receipt.
    static func review(_ record: AreaHandoffRecord, row: CJ, in state: ServerState) throws -> CJ {
        let task = record.targetTaskID
        guard let run = state.runs.first(where: { $0.id == task && $0.status == .waiting }),
              let request = state.context.requests[task], let attempt = request.attemptID,
              row["attempt"]?.uuid == attempt, row["approved"] == nil, row["approver"] == nil,
              var fields = row.objectValue, let area = state.app.areas.first(where: { $0.id == record.targetAreaID })
        else { throw ComponentAdapterError.denied }
        let token = AttemptToken(workspaceID: record.workspaceID, taskID: task, attemptID: attempt)
        let claim = ClaimedReply(owner: token, run: run, reviewModelID: request.reviewModelID)
        let live = try state.checkedHandoff(for: claim)
        try AreaHandoffExecution.checkSource(live, in: state)
        let pause = try Pause(live, request: request, in: state)
        try pause.check(row, record: live, request: request, in: state)
        let rule = pause.rule
        let name = "Pause automation"
        let change = "enabled = false"
        fields["summary"] = .string([name, "update", area.name, "", rule.name, change].joined(separator: "\n"))
        fields["review"] = .object([
            "operation": .string(name), "effects": .array([.string("update")]),
            "target": .string(area.name), "account": .string(""), "resources": .array([.string(rule.name)]),
            "arguments": .string(change), "management": .string("pauseRule")
        ])
        return .object(fields)
    }

    static func execute(_ execution: AreaHandoffExecution, record: AreaHandoffRecord,
                        request: ContextRequest) async throws -> UUID {
        let claim = execution.claim
        let receipt = try await execution.store.update { state -> UUID? in
            let scope = try execution.operations.policy.scope(for: request, in: state)
            let live = try state.checkedHandoff(for: claim)
            try AreaHandoffExecution.checkSource(live, in: state)
            guard execution.operations.registry.workspace == execution.gateway.host.directory,
                  scope.workspace == live.workspaceID, live.id == record.id, scope.area == live.targetAreaID
            else { throw ComponentAdapterError.denied }
            let pause = try Pause(live, request: request, in: state)
            let id = pause.id
            if live.receipt == nil {
                let index = try claim.index(in: state)
                guard live.status == .delivered, state.runs[index].hadComponentReview != true,
                      state.components.receipts[id] == nil, state.agentReceipts(request.taskID).isEmpty
                else { throw ComponentAdapterError.denied }
                state.components.receipts[id] = try pause.pending(request, attempt: claim.owner.attemptID,
                    issued: Int(Date.now.timeIntervalSince1970), in: state)
                state.runs[index].hadComponentReview = true
                try state.stopReply(claim, status: .waiting, reason: "componentApproval")
                try state.updateHandoff(for: request.taskID, status: .awaitingApproval, receipt: id)
                return nil
            }
            guard let row = state.components.receipts[id], row["approved"] == .bool(true),
                  let approver = row["approver"]?.uuid, let time = row["timestamp"]?.intValue,
                  let decision = row["decisionTime"]?.intValue, Double(decision) / 1000 >= Double(time),
                  Double(decision) / 1000 <= Date.now.timeIntervalSince1970,
                  Date.now.timeIntervalSince1970 < Double(time) + 300
            else { throw ComponentAdapterError.denied }
            try state.requirePairedDevice(approver)
            try pause.check(row, record: live, request: request, in: state)
            try execution.operations.manage(pause.edit, device: approver, state: &state) { current in
                guard let raw = current.components.rules[pause.rule.id] else { throw ComponentAdapterError.conflict }
                let after = try current.automation(raw)
                guard after.id == pause.rule.id, after.workspace == live.workspaceID, after.area == live.targetAreaID,
                      after.version == pause.rule.version + 1, !after.enabled, after.status == .paused,
                      after.editedBy == approver, after.current == nil, after.pending.isEmpty,
                      after.spent == pause.rule.spent, after.events.count == pause.rule.events.count,
                      var outcome = row.objectValue else { throw ComponentAdapterError.conflict }
                outcome["status"] = .string("ok")
                outcome["ruleVersion"] = .int(after.version)
                outcome["enabled"] = .bool(after.enabled)
                current.recordOutcome(.object(outcome), id: id)
                try current.completeAreaHandoff(request, receipt: id)
            }
            return id
        }
        guard let receipt else { throw ApprovalWait() }
        return receipt
    }
}
