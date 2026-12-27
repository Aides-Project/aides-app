import AidesCore
import Foundation

extension OperationGateway {
    /// Internal capability of the running agent. Neither the selection API nor
    /// a review client can submit a tool command or an automatic decision.
    func runProjectEdits(claim: ClaimedReply, model: ModelProfile, store: StateStore<ServerState>,
                         operation: UUID, commands: [ProjectToolEdit]?) async throws -> ProjectEditPlan? {
        try await store.applyRunEdits(self, claim: claim, model: model, operation: operation, commands: commands)
    }

    fileprivate func toolScope(_ claim: ClaimedReply, _ model: ModelProfile,
                               _ state: ServerState, status: WorkStatus = .running) throws -> ProjectEditToolPlan {
        try Task.checkCancellation()
        try claim.validate(in: state, model: model, status: status)
        guard let request = state.context.requests[claim.run.id], let intent = request.editIntent,
              request.attemptID == claim.owner.attemptID, request.needsNewApproval != true,
              state.context.mail[claim.run.id] == nil else { throw ProjectIO.changed }
        let grant = try intent.validate(request: request, run: claim.run, state: state, workspace: registry.workspace)
        return ProjectEditToolPlan(grant: grant, intent: intent, run: claim.run)
    }

    /// The decision identifies immutable bytes in the journal. Only that
    /// suspended request can still be approved; a later claim cannot inherit
    /// the ability to decide an unrelated or cancelled operation.
    func decideRunEdits(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision,
                        device: UUID, state: ServerState, journal: ProjectEditJournal) throws {
        try state.requirePairedDevice(device)
        guard batch.action == .apply, batch.grant.workspace == journal.workspace,
              let run = state.runs.first(where: { $0.id == batch.plan.run }),
              run.status == .waiting, run.error == "projectEditApproval",
              let request = state.context.requests[run.id], let attempt = request.attemptID,
              let model = state.app.models.first(where: { $0.id == run.modelID }),
              batch.plan.id == (try ProjectToolEdit.operation(run: run.id)),
              decision.id == batch.plan.id else { throw ProjectIO.changed }
        let claim = ClaimedReply(owner: .init(workspaceID: journal.workspace, taskID: run.id, attemptID: attempt),
                                 run: run, reviewModelID: request.reviewModelID)
        let scope = try toolScope(claim, model, state, status: .waiting)
        try scope.validate(batch)
        if let prior = batch.decision {
            guard prior == decision, batch.approver == device else { throw ProjectIO.changed }
            return
        }
        guard batch.selected == nil else { throw ProjectIO.changed }
        if !decision.selected.isEmpty {
            let history = try journal.batches(project: scope.grant.project)
            try batch.rejectUnresolvedOverlap(history)
            let prior = history.filter {
                $0.plan.run == run.id && $0.action == .apply && $0.plan.id != batch.plan.id
            }.flatMap { $0.plan.items }
            let items = batch.plan.items
            let risk = ProjectEditRiskPolicy.risk(items, prior: prior)
            guard try policy.editRule(grant: scope.grant, setting: scope.intent.setting,
                                      items: items, prior: prior, risk: risk) != .blocked else { throw ProjectIO.changed }
        }
        try executeBatch(&batch, decision: decision, device: device, state: state, journal: journal) {
            _ = try toolScope(claim, model, state, status: .waiting)
        }
    }
}

private extension ProjectEditToolPlan {
    func validate(_ batch: ProjectEditBatch) throws {
        guard batch.action == .apply, batch.grant == grant, batch.plan.run == run.id,
              batch.chat == run.chatID, batch.origin == run.inputMessageID,
              batch.requester == intent.device, batch.policy == intent.setting?.version,
              batch.plan.items.allSatisfy({ intent.allows($0.kind, path: $0.name, destination: $0.destination) })
        else { throw ProjectIO.changed }
    }
}

extension StateStore where State == ServerState {
    /// There is no suspension between the active claim, the journal lease
    /// and completion. On retry, return the durable result even if a provider
    /// failed after the write. Never regenerate or redispatch an old plan.
    fileprivate func applyRunEdits(_ gateway: OperationGateway, claim: ClaimedReply, model: ModelProfile,
                                   operation: UUID, commands: [ProjectToolEdit]?) throws -> ProjectEditPlan? {
        guard gateway.registry.workspace.standardizedFileURL == storageDirectory.standardizedFileURL,
              operation == (try ProjectToolEdit.operation(run: claim.run.id)) else { throw ProjectIO.changed }
        let state = snapshot()
        let scope = try gateway.toolScope(claim, model, state)
        let workspace = scope.grant.workspace
        var submitted = false
        let result = try ProjectEditJournal.access(directory: storageDirectory, workspace: workspace,
                                                   create: commands != nil) { journal -> ProjectEditBatch? in
            let history = try gateway.editBatches(project: scope.grant.project, state: state, journal: journal)
            if let existing = history.first(where: { $0.plan.id == operation }) {
                try scope.validate(existing)
                if let commands, existing.intent != (try scope.fingerprint(commands)) { throw ProjectIO.changed }
                return existing
            }
            guard let commands else { return nil }
            let proposal = try scope.prepare(commands, operation: operation, history: history)
            var batch = proposal.batch
            _ = try gateway.toolScope(claim, model, state)
            try journal.saveBatch(&batch)
            submitted = true
            if proposal.rule == .routine && !batch.plan.items.isEmpty {
                try gateway.executeBatch(&batch, decision: nil, device: scope.intent.device, state: state,
                                         journal: journal) {
                    _ = try gateway.toolScope(claim, model, state)
                }
            }
            return batch
        }
        guard let result, let batch = result else { return nil }
        if batch.selected == nil {
            guard batch.plan.expires > .now else { throw ProjectIO.changed }
            // A crash after saving a proposal but before recording dispatch
            // also lands here. Do not silently renew an unattended decision.
            try update { live in
                _ = try gateway.toolScope(claim, model, live)
                try live.stopReply(claim, status: .waiting, reason: "projectEditApproval")
            }
            throw ApprovalWait()
        }
        if submitted && !batch.plan.items.isEmpty {
            try update { live in
                _ = try claim.index(in: live)
                live.revise()
            }
        }
        return batch.plan
    }

    /// Persist the decision before releasing the wait. Both denial and
    /// approval produce a real observation for the next claimed attempt.
    func resumeRunEdits(_ batch: ProjectEditBatch) throws {
        guard batch.action == .apply, batch.selected != nil,
              let run = snapshot().runs.first(where: { $0.id == batch.plan.run }),
              run.status == .waiting, run.error == "projectEditApproval" else { return }
        try update { state in
            guard let i = state.runs.firstIndex(where: { $0.id == run.id }),
                  state.runs[i].inputMessageID == batch.origin, state.runs[i].chatID == batch.chat,
                  state.workspaceID == batch.grant.workspace,
                  state.context.requests[run.id]?.editIntent?.revision == batch.grant.binding.revision,
                  try ProjectToolEdit.operation(run: run.id) == batch.plan.id else { throw ProjectIO.changed }
            state.transitionRun(at: i, to: .queued)
            state.runs[i].updatedAt = .now
            state.runs[i].error = nil
            state.context.replyRevision = state.app.revision + 1
            state.revise()
        }
    }
}
