import AidesCore
import Foundation

extension OperationGateway {
    /// Internal capability of the running agent. Neither the selection API nor
    /// a review client can submit a tool command or an automatic decision.
    func runProjectEdits(claim: ClaimedReply, model: ModelProfile?, store: StateStore<ServerState>,
                         operation: UUID, commands: [ProjectToolEdit]?, step: Int = 0,
                         steering: SteeringSnapshot = .init()) async throws -> ProjectEditPlan? {
        let state = await store.snapshot()
        if commands != nil { try state.checkEditSteering(claim.run.id, planned: steering) }
        if let save = claim.run.weeklySave {
            guard model == nil else { throw ProjectIO.changed }
            try save.verify(commands, step: step)
        }
        if let intent = state.context.requests[claim.run.id]?.editIntent ?? claim.run.weeklySave?.intent,
           state.editFolders?[intent.project]?.remoteSelection != nil {
            guard operation == (try ProjectToolEdit.operation(run: claim.run.id, step: step)) else { throw ProjectIO.changed }
            let scope = try toolScope(claim, model, state)
            let tool = RemoteProjectTool(gateway: self, store: store, claim: claim, model: model,
                                         grant: scope.grant, intent: scope.intent)
            return try await tool.perform(commands, step: step)
        }
        return try await store.applyRunEdits(self, claim: claim, model: model, operation: operation,
                                             commands: commands, step: step, steering: steering)
    }

    func toolScope(_ claim: ClaimedReply, _ model: ModelProfile?,
                   _ state: ServerState, status: WorkStatus = .running) throws -> ProjectEditToolPlan {
        try Task.checkCancellation()
        guard let model else { return try reportScope(claim, state: state, status: status) }
        try claim.validate(in: state, model: model, status: status)
        guard let request = state.context.requests[claim.run.id], let intent = request.editIntent,
              request.attemptID == claim.owner.attemptID, request.needsNewApproval != true,
              state.context.mail[claim.run.id] == nil else { throw ProjectIO.changed }
        let grant = try intent.validate(request: request, run: claim.run, state: state, workspace: registry.workspace)
        let updates = request.steering
        try updates.validateDevices(in: state)
        return ProjectEditToolPlan(grant: grant, intent: try intent.reviewingDirectory(updates), run: claim.run)
    }

    private func waitingEdit(run id: UUID, workspace: UUID, state: ServerState) throws -> (ClaimedReply, ModelProfile?) {
        if let run = state.runs.first(where: { $0.id == id }), let save = run.weeklySave {
            guard save.intent.workspace == workspace else { throw ProjectIO.changed }
            return (save.claim(run), nil)
        }
        guard let run = state.runs.first(where: { $0.id == id }),
              run.status == .waiting, run.error == "projectEditApproval",
              let request = state.context.requests[id], let attempt = request.attemptID,
              let model = state.app.models.first(where: { $0.id == run.modelID }) else { throw ProjectIO.changed }
        return (ClaimedReply(owner: .init(workspaceID: workspace, taskID: id, attemptID: attempt),
                             run: run, reviewModelID: request.reviewModelID), model)
    }

    /// The device approving a write may differ from both the request origin
    /// and the resource Mac. Revalidate the original suspended claim too.
    func validateRemoteReview(run: UUID, grant: ProjectEditGrant, state: ServerState) throws -> ProjectEditIntent {
        let (claim, model) = try waitingEdit(run: run, workspace: grant.workspace, state: state)
        let scope = try toolScope(claim, model, state, status: .waiting)
        guard scope.grant == grant, grant.remoteSelection != nil else { throw ProjectIO.changed }
        return scope.intent
    }

    /// The decision identifies immutable bytes in the journal. Only that
    /// suspended request can still be approved; a later claim cannot inherit
    /// the ability to decide an unrelated or cancelled operation.
    func decideRunEdits(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision,
                        device: UUID, state: ServerState, journal: ProjectEditJournal) throws {
        guard let validate = try prepareRunDecision(batch, decision: decision, device: device,
                                                    state: state, journal: journal) else { return }
        try executeBatch(&batch, decision: decision, device: device, state: state, journal: journal) {
            try validate(state)
        }
    }

    func prepareRunDecision(_ batch: ProjectEditBatch, decision: ProjectEditDecision,
                            device: UUID, state: ServerState, journal: ProjectEditJournal) throws
        -> (@Sendable (ServerState) throws -> Void)? {
        try state.requirePairedDevice(device)
        guard batch.action == .apply, batch.grant.workspace == journal.workspace, batch.grant.remoteSelection == nil,
              batch.plan.id == (try state.waitingEditID(batch.plan.run)),
              decision.id == batch.plan.id else { throw ProjectIO.changed }
        let (claim, model) = try waitingEdit(run: batch.plan.run, workspace: journal.workspace, state: state)
        let scope = try toolScope(claim, model, state, status: .waiting)
        let planned = state.context.requests[claim.run.id]?.steering ?? .init()
        try state.checkEditSteering(claim.run.id)
        guard try planned.editStamp() == batch.steeringStamp else { throw SteeringChanged() }
        try scope.validate(batch)
        if let prior = batch.decision {
            guard prior == decision, batch.approver == device else { throw ProjectIO.changed }
            return nil
        }
        guard batch.selected == nil else { throw ProjectIO.changed }
        if !decision.selected.isEmpty {
            let history = try journal.batches(project: scope.grant.project)
            try batch.rejectUnresolvedOverlap(history)
            let prior: [ProjectEditItem]
            if scope.intent.directoryPath != nil, !planned.entries.isEmpty {
                // A replacement is a new proposal for the only item, not a
                // dependent write. Every older proposal must still be unsent.
                let active = try scope.directoryReview(history, updates: planned)
                guard active == batch.plan.id else { throw ProjectIO.changed }
                prior = []
            } else {
                prior = try ProjectEditStepDependency.recheck(batch, intent: scope.intent, history: history)
            }
            let items = batch.plan.items
            let risk = ProjectEditRiskPolicy.risk(items, prior: prior)
            guard try policy.editRule(grant: scope.grant, setting: scope.intent.setting,
                                      items: items, prior: prior, risk: risk) != .blocked else { throw ProjectIO.changed }
        }
        return { live in
            guard decision.id == (try live.waitingEditID(claim.run.id)) else { throw ProjectIO.changed }
            try live.checkEditSteering(claim.run.id, planned: planned)
            _ = try self.toolScope(claim, model, live, status: .waiting)
        }
    }
}

private extension ProjectEditToolPlan {
    /// A new, bounded operation ID leaves the previous sealed proposal in
    /// the journal. Never replace a decision, dispatch, or uncertain result.
    func directoryReview(_ history: [ProjectEditBatch], updates: SteeringSnapshot) throws -> UUID {
        let slot = updates.entries.count
        let current = try ProjectToolEdit.operation(run: run.id, step: slot)
        for item in history where item.plan.run == run.id && item.plan.id != current {
            guard item.action == .apply, item.grant == grant, item.chat == intent.chat,
                  item.origin == intent.origin, item.requester == intent.device,
                  item.policy == intent.setting?.version, item.selected == nil, item.receipts.isEmpty,
                  item.plan.items.count == 1, item.plan.items.first?.status == .pending,
                  item.plan.items.first?.directoryPaths != nil,
                  let previous = try ProjectToolEdit.step(run: run.id, operation: item.plan.id),
                  previous < slot else { throw SteeringChanged() }
        }
        return current
    }

    func validate(_ batch: ProjectEditBatch) throws {
        try run.weeklySave?.verify(batch.plan.items)
        guard batch.action == .apply, batch.grant == grant, batch.plan.run == run.id,
              batch.chat == run.chatID, batch.origin == run.inputMessageID,
              batch.requester == intent.device, batch.policy == intent.setting?.version,
              batch.plan.items.allSatisfy({
                  intent.matchesDirectory(path: $0.name, levels: $0.directoryPaths) &&
                      intent.allows($0.kind, path: $0.name, destination: $0.destination)
              })
        else { throw ProjectIO.changed }
    }
}

extension StateStore where State == ServerState {
    /// Revalidate the claim after acquiring the journal and before each
    /// individual dispatch. A retry observes the durable result only.
    fileprivate func applyRunEdits(_ gateway: OperationGateway, claim: ClaimedReply, model: ModelProfile?,
                                   operation: UUID, commands: [ProjectToolEdit]?, step: Int,
                                   steering: SteeringSnapshot) async throws -> ProjectEditPlan? {
        guard gateway.registry.workspace.standardizedFileURL == storageDirectory.standardizedFileURL,
              operation == (try ProjectToolEdit.operation(run: claim.run.id, step: step)) else { throw ProjectIO.changed }
        let grant = try gateway.toolScope(claim, model, snapshot()).grant
        guard grant.remoteSelection == nil else { throw ProjectIO.changed }
        var submitted = false
        let result = try await ProjectEditJournal.withHostLease(directory: storageDirectory, workspace: grant.workspace,
                                                               create: commands != nil) { journal -> ProjectEditBatch? in
            let state = snapshot()
            let scope = try gateway.toolScope(claim, model, state)
            guard scope.grant == grant else { throw ProjectIO.changed }
            let history = try gateway.editBatches(project: scope.grant.project, state: state, journal: journal)
            let updates = state.context.requests[claim.run.id]?.steering ?? .init()
            let replacement = scope.intent.directoryPath != nil && !updates.entries.isEmpty
            guard !replacement || step == 0 else { throw ProjectIO.changed }
            let active = try replacement ? scope.directoryReview(history, updates: updates) : operation
            if let existing = history.first(where: { $0.plan.id == active }) {
                if existing.selected == nil, try updates.editStamp() != existing.steeringStamp { throw SteeringChanged() }
                try scope.validate(existing)
                if let commands, existing.intent != (try scope.fingerprint(commands)) { throw ProjectIO.changed }
                return existing
            }
            guard let commands else { return nil }
            try state.checkEditSteering(claim.run.id, planned: steering)
            guard replacement || step > 0 || !history.contains(where: { $0.plan.run == claim.run.id }) else { throw ProjectIO.changed }
            let proposal = try scope.prepare(commands, operation: active, history: history, step: step)
            var batch = proposal.batch
            if let stamp = try steering.editStamp() { try batch.bindSteering(stamp) }
            try claim.run.weeklySave?.verify(batch.plan.items)
            _ = try gateway.toolScope(claim, model, state)
            try journal.saveBatch(&batch)
            submitted = true
            if proposal.rule == .routine && !batch.plan.items.isEmpty {
                try await executeHostBatch(&batch, decision: nil, device: scope.intent.device,
                                           gateway: gateway, journal: journal) { live in
                    try live.checkEditSteering(claim.run.id, planned: steering)
                    _ = try gateway.toolScope(claim, model, live)
                }
            }
            return batch
        }
        guard let result, let batch = result else { return nil }
        guard try gateway.toolScope(claim, model, snapshot()).grant == grant else { throw ProjectIO.changed }
        if batch.selected == nil {
            // A pending proposal is not a receipt. Once narrowed, preserve its
            // journal history but never resurface the original approval.
            if snapshot().context.requests[claim.run.id]?.steering.readOnly == true { return nil }
            guard batch.plan.expires > .now else { throw ProjectIO.changed }
            // A crash after saving a proposal but before recording dispatch
            // also lands here. Do not silently renew an unattended decision.
            try update { live in
                _ = try gateway.toolScope(claim, model, live)
                try live.checkEditSteering(claim.run.id)
                guard try live.context.requests[claim.run.id]?.steering.editStamp() == batch.steeringStamp
                else { throw SteeringChanged() }
                try live.stopReply(claim, status: .waiting, reason: "projectEditApproval")
                live.context.requests[claim.run.id]?.editWaitID = batch.plan.id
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
        let state = snapshot()
        guard batch.action == .apply, batch.selected != nil,
              let run = state.runs.first(where: { $0.id == batch.plan.run }),
              run.status == .waiting, run.error == "projectEditApproval",
              batch.plan.id == (try state.waitingEditID(run.id)) else { return }
        try releaseEditWait(run: run.id, origin: batch.origin, chat: batch.chat, grant: batch.grant,
                            operation: batch.plan.id, outcome: batch.plan.items.first?.status)
    }

    /// Called only with the authenticated target's journal projection. A
    /// pending, expired or unavailable review cannot release a suspended run.
    func resumeRemoteReview(_ results: ProjectEditResults, grant: ProjectEditGrant, settled: [UUID]? = nil) throws {
        let state = snapshot()
        guard let run = state.runs.first(where: { $0.id == results.run }),
              run.status == .waiting, run.error == "projectEditApproval" else { return }
        let operation = try state.waitingEditID(run.id)
        // A net change can retain the first operation's identity even after
        // the second step commits. Only a terminal private receipt on the
        // resource device may attest to a folded step.
        let exact = results.files.filter { $0.operation == operation && $0.action == .apply }
        let rows = exact.isEmpty && settled?.contains(operation) == true
            ? results.files.filter { $0.action == .apply } : exact
        guard !rows.isEmpty, !results.reviews.contains(where: { $0.id == operation }),
              rows.allSatisfy({ $0.status != .pending && $0.status != .unavailable && $0.status != .dispatched })
        else { return }
        let gateway = OperationGateway(registry: .init(workspace: storageDirectory))
        let intent = try gateway.validateRemoteReview(run: run.id, grant: grant, state: state)
        guard results.chat == intent.chat, results.binding == intent.revision, results.target == intent.target,
              results.area == intent.area, results.project == intent.project, results.revision > 0,
              rows.allSatisfy({
                  intent.matchesDirectory(path: $0.name, levels: $0.directoryPaths) &&
                      intent.allows($0.kind, path: $0.name, destination: $0.destination)
              })
        else { throw ProjectIO.changed }
        try releaseEditWait(run: run.id, origin: intent.origin, chat: intent.chat, grant: grant,
                            operation: operation, outcome: exact.first?.status)
    }

    private func releaseEditWait(run: UUID, origin: UUID, chat: UUID, grant: ProjectEditGrant,
                                 operation: UUID, outcome: ProjectEditStatus?) throws {
        try update { state in
            guard let i = state.runs.firstIndex(where: { $0.id == run }),
                  state.runs[i].inputMessageID == origin, state.runs[i].chatID == chat,
                  state.workspaceID == grant.workspace, state.editFolders?[grant.project] == grant,
                  try state.waitingEditID(run) == operation else { throw ProjectIO.changed }
            if let save = state.runs[i].weeklySave {
                guard save.request.binding == grant.binding.revision, let outcome else { throw ProjectIO.changed }
                return try state.finishWeeklySave(run, status: outcome)
            }
            guard state.context.requests[run]?.editIntent?.revision == grant.binding.revision else { throw ProjectIO.changed }
            state.context.requests[run]?.editWaitID = nil
            state.transitionRun(at: i, to: .queued)
            state.runs[i].updatedAt = .now
            state.runs[i].error = nil
            state.context.replyRevision = state.app.revision + 1
            state.revise()
        }
    }
}
