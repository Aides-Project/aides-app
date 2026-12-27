import AidesCore
import Foundation

extension OperationGateway {
    /// Called only in the store's synchronous turn, with the host journal
    /// lease held. The caller supplies the live claim / exact inverse check.
    /// There is no client parameter corresponding to an automatic decision.
    func executeBatch(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision?,
                      device: UUID, state: ServerState, journal: ProjectEditJournal,
                      validate: () throws -> Void) throws {
        try validate()
        var approved = batch
        try approved.authorize(decision, device: device)
        let scope = try validateExecution(approved, state: state)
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
        for i in pending {
            let witness = try ProjectEditWitness(batch: batch, index: i, workspace: workspace)
            let dispatch: ProjectEditReceipt
            do {
                try validate()
                _ = try validateExecution(batch, state: state, checkRisk: false)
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
            let until = ContinuousClock.now + .seconds(12)
            do {
                let verified = try witness.commit(dispatch) {
                    try validate()
                    _ = try validateExecution(batch, state: state, checkRisk: false)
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
            if !success { return }
        }
    }

    private func validateExecution(_ batch: ProjectEditBatch, state: ServerState,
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
        guard batch.selected != nil,
              batch.plan.items.contains(where: { [.dispatched, .unknown, .pending].contains($0.status) })
        else { return }
        let previous = batch
        for index in batch.plan.items.indices {
            let item = batch.plan.items[index]
            guard item.status == .dispatched || item.status == .unknown else { continue }
            guard let receipt = batch.receipts[item.id],
                  let grant = try? policy.editGrant(project: batch.plan.project, device: batch.requester, state: state,
                                                    workspace: registry.workspace, revision: batch.grant.binding.revision),
                  grant == batch.grant else {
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
                try ProjectEditWitness(batch: batch, index: i, workspace: registry.workspace).abandon()
            }
        }
    }
}

private extension ProjectEditWitness {
    func commit(_ receipt: ProjectEditReceipt, validate: () throws -> Void) throws -> ProjectEditReceipt {
        try FileSaveDisk.commitLock.withLock {
            try receipt.storage.withParent(recovery: true) { storage in
                if item.kind == .move || item.kind == .delete {
                    try ProjectEditRelocation.commit(item: item, source: source, destination: destination,
                                                     grant: grant, storage: storage, slot: slot) {
                        try validate()
                        try unchanged(receipt)
                    }
                } else {
                    guard receipt.staged != nil else { throw ProjectIO.changed }
                    try source.withParent(grant: grant) { project, leaf in
                        try validate()
                        try unchanged(receipt)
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
