import AidesCore
import Darwin
import Foundation

extension OperationGateway {
    /// Runs synchronously under the workspace journal lease. The client names
    /// visible rows, never a path, a recovery slot or a proposed replacement.
    func reverseEdits(run: UUID, request: ProjectEditReverseRequest, batches: [ProjectEditBatch],
                      device: UUID, state: ServerState, journal: ProjectEditJournal) throws {
        let scope = try ProjectEditResultScope(run: run, device: device, state: state, gateway: self)
        let grant = scope.grant
        let selected = Set(request.selected)
        guard scope.editable, journal.workspace == grant.workspace, request.action != .apply,
              (1...ProjectEditBudget.hardItems).contains(selected.count), selected.count == request.selected.count,
              request.revision > 0 else { throw ProjectIO.changed }

        let action: ProjectEditAction = request.action == .undo ? .undo : .redo
        let intent = try TaskBasis.fingerprint([
            "project.edit.reverse.1", run.uuidString, device.uuidString, grant.binding.revision.uuidString,
            TaskBasis.fingerprint(request)
        ])
        if let prior = batches.first(where: { $0.plan.id == request.id }) {
            guard scope.contains(prior), prior.action == action, prior.requester == device, prior.intent == intent
            else { throw ProjectIO.changed }
            // Includes interrupted, pending-review, denied and partial results.
            // Even an undelivered response is never permission to redispatch.
            return
        }
        let project = try journal.batches(project: grant.project)
        guard project.filter({ $0.grant == grant }) == batches,
              batches.filter(scope.contains).map(\.revision).max() == request.revision,
              let chat = state.app.chats.first(where: { $0.id == scope.run.chatID }) else { throw ProjectIO.changed }
        let chains = try editChains(run: run, batches: batches, device: device, state: state)
            .filter { selected.contains($0.file.id) }
        guard chains.count == selected.count else { throw ProjectIO.changed }
        let proposed = try ProjectEditReversal(chains: chains, action: action, history: batches)
        let rule = try proposed.rule(grant: grant, setting: chat.approval)
        let expiry = min(proposed.deadline, Date.now.addingTimeInterval(OperationLimits.approvalLifetime))
        let plan = ProjectEditPlan(id: request.id, run: run, project: grant.project, device: grant.grantor,
                                   undoOf: nil, expires: expiry, recoveryExpires: expiry, sequence: 1,
                                   fingerprint: "", items: proposed.items)
        var batch = try ProjectEditBatch(plan: plan, grant: grant, chat: scope.run.chatID,
                                         origin: scope.run.inputMessageID, requester: device,
                                         policy: chat.approval?.version, intent: intent, targets: proposed.targets,
                                         destinations: proposed.destinations, action: action,
                                         predecessors: proposed.predecessors, incoming: proposed.incoming)
        try batch.rejectUnresolvedOverlap(project)
        try proposed.check()
        try journal.saveBatch(&batch)
        if rule == .routine {
            try executeBatch(&batch, decision: nil, device: device, state: state,
                             journal: journal, validate: proposed.check)
        }
    }

    /// A human choice can narrow the original proposal. Resolve each selected
    /// predecessor again: another run may have edited the same file during review.
    func decideReverseEdits(_ batch: inout ProjectEditBatch, decision: ProjectEditDecision,
                            device: UUID, state: ServerState, journal: ProjectEditJournal) throws {
        let run = batch.plan.run
        let scope = try ProjectEditResultScope(run: run, device: device, state: state, gateway: self)
        guard scope.editable, journal.workspace == scope.grant.workspace, scope.contains(batch),
              batch.action != .apply, decision.id == batch.plan.id else { throw ProjectIO.changed }
        if let prior = batch.decision {
            guard prior == decision, batch.approver == device else { throw ProjectIO.changed }
            return
        }
        guard scope.permitsReview(batch, state: state) else { throw ProjectIO.changed }
        if decision.selected.isEmpty {
            try executeBatch(&batch, decision: decision, device: device, state: state, journal: journal) {
                try Task.checkCancellation()
            }
            return
        }
        let project = try journal.batches(project: scope.grant.project)
        let history = project.filter { $0.grant == scope.grant && $0.plan.id != batch.plan.id }
        let chosen = Set(decision.selected)
        let items = batch.plan.items.filter { chosen.contains($0.id) }
        var ids = [UUID: UUID]()
        for item in items {
            guard let prior = batch.predecessors[item.id], ids.updateValue(item.id, forKey: prior) == nil
            else { throw ProjectIO.changed }
        }
        let chains = try editChains(run: run, batches: history, device: device, state: state)
            .filter { ids[$0.head.item.id] != nil }
        guard chains.count == decision.selected.count,
              let chat = state.app.chats.first(where: { $0.id == batch.chat }) else { throw ProjectIO.changed }
        let proposed = try ProjectEditReversal(chains: chains, action: batch.action, history: history, ids: ids)
        guard proposed.items == items, proposed.targets == batch.targets.filter({ chosen.contains($0.key) }),
              proposed.destinations == batch.destinations.filter({ chosen.contains($0.key) }),
              proposed.incoming == batch.incoming.filter({ chosen.contains($0.key) }) else { throw ProjectIO.changed }
        _ = try proposed.rule(grant: scope.grant, setting: chat.approval)
        try batch.rejectUnresolvedOverlap(project)
        try executeBatch(&batch, decision: decision, device: device, state: state,
                         journal: journal, validate: proposed.check)
    }
}

/// The original receipts determine ordering, independently of the order in
/// which a client selected rows. Each entry names one exact, disjoint object.
private struct ProjectEditReversal {
    var items = [ProjectEditItem]()
    var targets = [UUID: ProjectEditTarget]()
    var destinations = [UUID: ProjectEditTarget]()
    var predecessors = [UUID: UUID]()
    var incoming = [UUID: ComponentFilePin]()
    var deadline = Date.distantFuture
    private var assessed = [ProjectEditItem]()

    init(chains: [ProjectEditVersionChain], action: ProjectEditAction, history: [ProjectEditBatch],
         ids: [UUID: UUID] = [:]) throws {
        guard !chains.isEmpty else { throw ProjectIO.changed }
        let ordered = chains.sorted {
            if action == .undo { return ($0.steps.last?.receipt.order ?? 0) > ($1.steps.last?.receipt.order ?? 0) }
            return $0.file.order < $1.file.order
        }
        for chain in ordered {
            try Task.checkCancellation()
            let head = chain.head
            let id = ids[head.item.id] ?? UUID()
            guard let source = chain.source, let expires = head.receipt.expires,
                  head.receipt.status == .verified, head.item.status == .verified,
                  action == .undo ? chain.file.canUndo : chain.file.canRedo else { throw ProjectIO.changed }
            let item = try action == .undo ? chain.undoItem(id: id) : chain.redoItem(id: id, history: history)
            deadline = min(deadline, expires)
            targets[id] = source
            destinations[id] = chain.destination
            predecessors[id] = head.item.id
            incoming[id] = head.receipt.recovery
            items.append(item)
            // Returning our own verified creation to private storage is the
            // inverse of a create. It cannot authorize an arbitrary deletion.
            // The actual .delete permission is independently required below
            // and checked again on the immutable batch by the executor.
            if action == .undo && item.kind == .delete {
                guard chain.steps.first?.item.kind == .create, item.beforeDigest == source.digest,
                      source.pin != nil, head.receipt.recovery == nil else { throw ProjectIO.changed }
                assessed.append(ProjectEditItem(id: id, kind: .create, name: item.name, destination: nil,
                    before: nil, after: item.before, beforeDigest: nil, afterDigest: item.beforeDigest,
                    beforeBytes: 0, afterBytes: item.beforeBytes, status: .pending))
            } else {
                assessed.append(item)
            }
        }
        try check()
    }

    func check() throws {
        try Task.checkCancellation()
        guard deadline > .now else { throw ProjectIO.changed }
    }

    func rule(grant: ProjectEditGrant, setting: ApprovalSetting?) throws -> OperationRule {
        var risk = ProjectEditRiskPolicy.risk(assessed)
        for item in items {
            guard grant.binding.access.allows(item.kind, path: item.name, destination: item.destination)
            else { throw ProjectIO.changed }
            for (pin, recovery) in [(targets[item.id]?.pin, false), (incoming[item.id], true)] {
                guard let pin else { continue }
                let mode = try pin.withParent(recovery: recovery) { try FileSaveDisk.pinnedInfo($0, pin).st_mode }
                guard mode & 0o6000 == 0 else { throw ProjectIO.changed }
                if mode & 0o111 != 0 && risk == .ordinary { risk = .review }
            }
        }
        let rule = try Policy().editRule(grant: grant, setting: setting, items: assessed, risk: risk)
        guard rule == .routine || rule == .human else { throw ProjectIO.changed }
        return rule
    }
}
