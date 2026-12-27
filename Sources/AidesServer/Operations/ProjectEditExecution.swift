import AidesCore
import Foundation

extension StateStore where State == ServerState {
    /// The journal lease spans the batch. The actor and the disk commit lock
    /// do not. Let service requests run before each new dispatch, then take a
    /// fresh snapshot. Never suspend between validation and the saved result.
    func executeHostBatch(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision?, device: UUID,
                          gateway: OperationGateway, journal: ProjectEditJournal,
                          validate: (ServerState) throws -> Void) async throws {
        let initial = snapshot()
        let scope = try gateway.authorizeLocalBatch(&batch, decision: decision, device: device, journal: journal,
            validate: { try validate(initial) },
            check: { try gateway.validateExecution($0, state: initial, checkRisk: $1) })
        for index in batch.plan.items.indices where batch.plan.items[index].status == .pending {
            await Task.yield()
            let live = snapshot()
            let run = batch.plan.run
            let applying = batch.action == .apply
            try gateway.executeItem(index, batch: &batch, scope: scope, journal: journal, validate: {
                try Task.checkCancellation()
                if applying, live.runs.first(where: { $0.id == run })?.status == .cancelled {
                    throw CancellationError()
                }
                try validate(live)
            }, check: { try gateway.validateExecution($0, state: live, checkRisk: $1) },
            permit: { _, _ in ContinuousClock.now + .seconds(12) })
        }
    }
}

extension OperationGateway {
    /// Called only in the store's synchronous turn, with the host journal
    /// lease held. The caller supplies the live claim / exact inverse check.
    /// There is no client parameter corresponding to an automatic decision.
    func executeBatch(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision?,
                      device: UUID, state: ServerState, journal: ProjectEditJournal,
                      validate: () throws -> Void) throws {
        try executeLocalBatch(&batch, decision: decision, device: device, journal: journal, validate: validate,
                              check: { try validateExecution($0, state: state, checkRisk: $1) },
                              permit: { _, _ in ContinuousClock.now + .seconds(12) })
    }

    /// Only the paired-device executor needs a round trip for a permit.
    /// Request it after a durable dispatch, outside the commit lock. The
    /// commit itself contains only synchronous, local checks and disk I/O.
    func executeLocalBatch(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision?,
                           device: UUID, journal: ProjectEditJournal, validate: () throws -> Void,
                           check: (ProjectEditBatch, Bool) throws -> OperationScope,
                           permit: (UUID, String) throws -> ContinuousClock.Instant) throws {
        let scope = try authorizeLocalBatch(&batch, decision: decision, device: device, journal: journal,
                                            validate: validate, check: check)
        for index in batch.plan.items.indices where batch.plan.items[index].status == .pending {
            try executeItem(index, batch: &batch, scope: scope, journal: journal, validate: validate,
                            check: check, permit: permit)
        }
    }

    fileprivate func authorizeLocalBatch(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision?,
                                         device: UUID, journal: ProjectEditJournal, validate: () throws -> Void,
                                         check: (ProjectEditBatch, Bool) throws -> OperationScope) throws -> OperationScope {
        try validate()
        var approved = batch
        try approved.authorize(decision, device: device)
        let scope = try check(approved, true)
        let workspace = registry.workspace
        let pending = approved.plan.items.indices.filter { approved.plan.items[$0].status == .pending }
        let vault = ProjectEditRecovery(directory: workspace, workspace: approved.grant.workspace)
        try vault.preflight(root: approved.grant.root, sizes: pending.map { index in
            approved.plan.items[index].beforeBytes + approved.plan.items[index].afterBytes
        })
        for i in pending {
            let witness = try ProjectEditWitness(batch: approved, index: i, workspace: workspace)
            try witness.preflight()
        }
        try journal.saveBatch(&approved)
        batch = approved
        record(.init(scope: scope, id: batch.plan.id, action: batch.automatic ? "project.edit.policy" : "project.edit.review",
                     fingerprint: batch.plan.fingerprint, outcome: pending.isEmpty ? .denied : .allowed,
                     target: batch.plan.device))
        return scope
    }

    fileprivate func executeItem(_ i: Int, batch: inout ProjectEditBatch, scope: OperationScope,
                                 journal: ProjectEditJournal, validate: () throws -> Void,
                                 check: (ProjectEditBatch, Bool) throws -> OperationScope,
                                 permit: (UUID, String) throws -> ContinuousClock.Instant) throws {
        let workspace = registry.workspace
        let witness = try ProjectEditWitness(batch: batch, index: i, workspace: workspace)
        let dispatch: ProjectEditReceipt
        do {
            try validate()
            _ = try check(batch, false)
            dispatch = try witness.prepare(operation: batch.plan.id, order: journal.nextEditOrder())
        } catch {
            let failed = error is StorageError || error is CancellationError
            batch.setStatus(i, failed ? .failed : .conflict,
                            reason: error is StorageError ? "recovery" : error is CancellationError ? "cancelled" : "conflict")
            batch.stopRemainder()
            try journal.saveBatch(&batch)
            return
        }
        batch.setStatus(i, .dispatched, receipt: dispatch)
        // Failure to publish, even after the index rename, means stop.
        // Leave both pins intact for the next exclusive reader.
        try journal.saveBatch(&batch)
        record(.init(scope: scope, id: witness.item.id, action: "project.edit.dispatch",
                     fingerprint: batch.plan.fingerprint, outcome: .allowed, target: batch.plan.device))
        do {
            let until = try permit(witness.item.id, batch.plan.fingerprint)
            let verified = try witness.commit(dispatch, until: until) {
                try validate()
                _ = try check(batch, false)
                guard ContinuousClock.now < until, batch.selected?.contains(witness.item.id) == true,
                      batch.receipts[witness.item.id] == dispatch else { throw ProjectIO.changed }
                try Task.checkCancellation()
            }
            batch.setStatus(i, .verified, receipt: verified)
        } catch ComponentAdapterError.unknown {
            batch.setStatus(i, .unknown, reason: "unknown")
        } catch {
            witness.abandon()
            if error is CancellationError {
                batch.setStatus(i, .failed, reason: "cancelled")
            } else if (error as? ComponentAdapterError) == .failed {
                batch.setStatus(i, .failed, reason: "disk")
            } else {
                batch.setStatus(i, .conflict, reason: "conflict")
            }
        }
        let success = batch.plan.items[i].status == .verified
        if !success { batch.stopRemainder() }
        try journal.saveBatch(&batch)
        record(.init(scope: scope, id: witness.item.id, action: "project.edit.result",
                     fingerprint: batch.plan.fingerprint, outcome: success ? .completed : .failed,
                     target: batch.plan.device))
    }

    fileprivate func validateExecution(_ batch: ProjectEditBatch, state: ServerState,
                                   checkRisk: Bool = true) throws -> OperationScope {
        let grant = try policy.editGrant(project: batch.plan.project, device: batch.requester, state: state,
                                          workspace: registry.workspace, revision: batch.grant.binding.revision)
        if let approver = batch.approver { try state.requirePairedDevice(approver) }
        guard batch.plan.expires > .now, grant == batch.grant,
              let run = state.runs.first(where: { $0.id == batch.plan.run }),
              run.chatID == batch.chat, run.inputMessageID == batch.origin,
              let chat = state.app.chats.first(where: { $0.id == batch.chat && $0.archivedAt == nil }),
              chat.approval?.version == batch.policy, chat.projectID == grant.project,
              chat.areaID == grant.area else { throw ProjectIO.changed }
        if batch.action == .apply {
            guard batch.selected?.isEmpty == true || run.status == .running || run.status == .waiting else {
                throw ProjectIO.changed
            }
            if checkRisk {
                let items = batch.plan.items
                let rule = try policy.editRule(grant: grant, setting: chat.approval, items: items,
                                               risk: ProjectEditRiskPolicy.risk(items))
                guard rule != .blocked, !batch.automatic || rule == .routine else { throw ProjectIO.changed }
            }
        }
        return .init(workspace: grant.workspace, device: batch.approver ?? batch.requester, area: grant.area,
                     project: grant.project, chat: chat.id, run: run.id, origin: batch.origin)
    }

    func editBatches(project: UUID, state: ServerState, journal: ProjectEditJournal) throws -> [ProjectEditBatch] {
        var batches = try journal.batches(project: project)
        for i in batches.indices {
            try reconcileBatch(&batches[i], state: state, journal: journal)
        }
        return batches.sorted { $0.revision < $1.revision }
    }

    /// An exclusive lease cannot be held by an active publisher. A previous
    /// attempt's observations may be checked, never performed a second time.
    func reconcileBatch(_ batch: inout ProjectEditBatch, state: ServerState, journal: ProjectEditJournal) throws {
        try reconcileLocalBatch(&batch, journal: journal) { candidate in
            let current = try? policy.editGrant(project: candidate.plan.project, device: candidate.requester,
                                                state: state, workspace: registry.workspace,
                                                revision: candidate.grant.binding.revision)
            return current == candidate.grant
        }
    }

    func reconcileLocalBatch(_ batch: inout ProjectEditBatch, journal: ProjectEditJournal,
                             authorized: (ProjectEditBatch) -> Bool) throws {
        guard batch.selected != nil,
              batch.plan.items.contains(where: { [.dispatched, .unknown, .pending].contains($0.status) })
        else { return }
        let previous = batch
        for index in batch.plan.items.indices {
            let item = batch.plan.items[index]
            guard item.status == .dispatched || item.status == .unknown else { continue }
            guard let receipt = batch.receipts[item.id], authorized(batch) else {
                batch.setStatus(index, .unknown, reason: "unknown")
                continue
            }
            let witness = try ProjectEditWitness(batch: batch, index: index, workspace: registry.workspace)
            FileSaveDisk.commitLock.withLock {
                if let result = try? witness.verified(receipt) {
                    batch.setStatus(index, .verified, receipt: result)
                } else if (try? witness.unchanged(receipt)) != nil {
                    batch.setStatus(index, .failed, reason: "interrupted")
                } else {
                    batch.setStatus(index, .unknown, reason: "unknown")
                }
            }
        }
        batch.stopRemainder()
        if batch != previous {
            try journal.saveBatch(&batch)
            for i in batch.plan.items.indices where batch.plan.items[i].reason == "interrupted" {
                let witness = try ProjectEditWitness(batch: batch, index: i, workspace: registry.workspace)
                witness.abandon()
            }
        }
    }
}

private extension ProjectEditWitness {
    func commit(_ receipt: ProjectEditReceipt, until: ContinuousClock.Instant,
                validate: () throws -> Void) throws -> ProjectEditReceipt {
        try FileSaveDisk.commitLock.withLock {
            if item.directoryPaths != nil {
                try commitDirectories(receipt, until: until, validate: validate)
                do { return try verified(receipt, committed: true) }
                catch { throw ComponentAdapterError.unknown }
            }
            return try receipt.storage.withParent(recovery: true) { storage in
                if item.kind == .move || item.kind == .delete {
                    try ProjectEditRelocation.commit(item: item, source: source, destination: destination,
                                                     grant: grant, storage: storage, slot: slot) {
                        try validate()
                        try unchanged(receipt)
                        guard ContinuousClock.now < until else { throw CancellationError() }
                    }
                } else {
                    guard receipt.staged != nil else { throw ProjectIO.changed }
                    try source.withParent(grant: grant) { project, leaf in
                        try validate()
                        try unchanged(receipt)
                        guard ContinuousClock.now < until else { throw CancellationError() }
                        try ProjectEditExchange.commit(from: storage, old: slot, to: project, new: leaf,
                                                       swap: item.kind == .modify)
                    }
                }
                // This is beyond the one visible mutation. Do not allow a
                // cancellation, stale target or I/O error to discard a pin.
                do { return try verified(receipt) }
                catch { throw ComponentAdapterError.unknown }
            }
        }
    }
}
