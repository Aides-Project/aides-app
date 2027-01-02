import AidesCore
import Foundation

/// A changed generation invalidates an unsent proposal, not the attempt or
/// its receipts. Queue entries and display-only changes never participate.
struct SteeringChanged: Error {}

struct SteeringSnapshot: Sendable, Equatable {
    struct Entry: Sendable, Equatable, Encodable {
        let id: UUID
        let device: UUID
        let sequence: Int
        let text: String
        let cloudModel: TaskBasis.Model?
        let cloudPreferenceRevision: Int?

        static func == (lhs: Entry, rhs: Entry) -> Bool {
            lhs.id == rhs.id && lhs.device == rhs.device && lhs.sequence == rhs.sequence &&
                lhs.text.utf8.elementsEqual(rhs.text.utf8) && lhs.cloudModel == rhs.cloudModel &&
                lhs.cloudPreferenceRevision == rhs.cloudPreferenceRevision
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var noLookup = false
    var excludesHistory: Bool { noLookup }
    // The original approval covers its original operation. An amendment
    // cannot carry that authority over to a new write or a different target.
    var readOnly: Bool { noLookup || !entries.isEmpty }
    var sequence: Int { entries.last?.sequence ?? 0 }

    init(_ additions: [RunFollowUp]? = nil) {
        for item in additions ?? [] where item.display.mode == .steer {
            if item.legacyDelivery {
                noLookup = true
                continue
            }
            let update = item.display
            guard update.status == .received || update.status == .applied,
                  let text = item.steeringText else { continue }
            entries.append(.init(id: update.id, device: item.deviceID, sequence: update.sequence,
                                 text: text, cloudModel: item.cloudModel,
                                 cloudPreferenceRevision: item.cloudPreferenceRevision))
        }
    }

    /// Approvals bind exactly the supplementary user instructions used in
    /// the plan. A queue entry or an answered status check changes neither.
    func editStamp() throws -> String? {
        entries.isEmpty ? nil : try TaskBasis.fingerprint(entries)
    }

    func blocks(_ action: ProjectAction) -> Bool {
        noLookup || (readOnly && !action.retryableRead)
    }

    func validateDevices(in state: ServerState) throws {
        guard !noLookup else { throw ObsoleteAttempt() }
        for id in Set(entries.map(\.device)) { try state.requirePairedDevice(id) }
    }
}

extension ContextRequest {
    var steering: SteeringSnapshot { SteeringSnapshot(followUps) }

    /// Resuming a live planner neither needs nor grants web or terminal
    /// access. Only the ordinary request that acquired the current grant can
    /// reuse its own in-memory turn. Dispatch still checks each actual source.
    var permitsLookupContinuation: Bool {
        permitsDefaultTools && basis?.defaultTools == true &&
            (hostActionAttempt == nil || hostActionAttempt == attemptID) &&
            !hasQuestion && needsNewApproval != true && !steering.noLookup
    }

    /// A superseded conversation that only discussed tools has no effects
    /// to reconcile. Revalidate the original offer and start a fresh session.
    /// Neither a decision nor any terminal state transfers between sessions.
    func mayReofferHost(in state: ServerState) -> Bool {
        guard permitsLookupContinuation, hostActionAttempt == nil,
              let offer = ordinaryHostOffer, state.agentToolOffer(for: deviceID) == offer,
              let run = state.runs.first(where: { $0.id == taskID && $0.status == .running })
        else { return false }
        return run.hostReview == nil && run.hostActionHistory?.isEmpty != false
    }
}

extension ServerState {
    /// Use only at a *new* handoff. Never reject an already-issued
    /// operation's receipt merely because the user has since narrowed scope.
    func checkSteering(_ id: UUID, before action: ProjectAction) throws {
        guard let current = context.requests[id]?.steering else { throw ObsoleteAttempt() }
        try current.validateDevices(in: self)
        if current.blocks(action) { throw SteeringChanged() }
    }

    func checkEditSteering(_ id: UUID, planned: SteeringSnapshot? = nil) throws {
        guard let current = context.requests[id]?.steering else { return } // Independent weekly save.
        try current.validateDevices(in: self)
        guard !current.readOnly, planned == nil || current == planned else { throw SteeringChanged() }
    }

    /// A document or tool cannot confer permission to send a supplement.
    /// Keep untrusted generated arguments on the host for steered tasks.
    func checkComponentSteering(_ request: ContextRequest, operation: CJ) throws {
        let live = context.requests[request.taskID]?.steering ?? .init()
        guard live.sequence > 0 || request.steering.sequence > 0 || live.noLookup || request.steering.noLookup else { return }
        guard live == request.steering else { throw SteeringChanged() }
        try live.validateDevices(in: self)
        let effects = Set(operation["effects"]?.strings ?? [])
        guard !live.noLookup, !effects.isEmpty, !effects.contains("outbound"),
              operation["connection"] == nil,
              let execution = operation["execution"],
              let adapter = execution["adapter"]?.text, ["storage", "javascript"].contains(adapter),
              !live.readOnly || (effects == ["read"] && execution["proposes"] == nil)
        else { throw ComponentAdapterError.denied }
    }

    /// A crash can leave the task waiting even after a decision or dispatch
    /// was saved. Inspect only that review under the journal lease. Opening
    /// the actual results panel reconciles it.
    func waitingProjectEdit(for entry: RunFollowUp, directory: URL) -> ProjectEditBatch? {
        let run = entry.display.taskID
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: directory))
        guard let scope = try? ProjectEditResultScope(run: run, device: entry.deviceID, state: self, gateway: gateway),
              scope.grant.remoteSelection == nil, let id = try? waitingEditID(run),
              let batch = try? ProjectEditJournal.access(directory: directory, workspace: scope.grant.workspace,
                  create: false, { try $0.progressBatch(id, project: scope.grant.project) }),
              batch.action == .apply, scope.contains(batch),
              batch.selected != nil || scope.permitsReview(batch, state: self) else { return nil }
        return batch
    }

    /// Record the full amendment in order. The worker will mark it applied
    /// only after handing it to the originally approved model.
    mutating func reviewSteering(at index: Int, edit: ProjectEditBatch?) throws {
        let run = runs[index]
        guard let request = context.requests[run.id], !request.hasQuestion,
              let items = request.followUps, let latest = items.last,
              latest.display.sequence == items.count, latest.display.status == .received, latest.steeringText != nil
        else { throw ObsoleteAttempt() }
        // Retire the pending proposal in the amendment transaction, before
        // either peer can approve it. An already dispatched operation still
        // owns its receipt and must be reconciled under its original identity.
        if run.hostReview?.status == .pending { expireHostReview(task: run.id) }
        let pendingApproval = ["ask", "manual", "reviewSuggested", "reviewUnavailable", "componentApproval",
                               "projectEditApproval"].contains(run.error ?? "")
        // A pending edit binds exact targets and bytes. Even an amendment
        // permitting writes cannot transfer that review to a changed plan.
        guard run.status == .waiting, request.needsNewApproval != true, pendingApproval else { return }
        // Only an undecided proposal can be superseded. A decision may
        // already have written to disk before the host lost its response.
        if run.error == "projectEditApproval" {
            guard let edit, edit.selected == nil else { return }
        }
        requeueForSteering(at: index)
    }

    mutating func requeueForSteering(at index: Int) {
        context.requests[runs[index].id]?.editWaitID = nil
        transitionRun(at: index, to: .queued)
        runs[index].error = nil
        runs[index].updatedAt = .now
        context.replyRevision = app.revision + 1
    }

    /// Acknowledge exactly the ordered prefix actually handed to the model.
    mutating func applySteering(_ snapshot: SteeringSnapshot, to id: UUID) throws {
        guard snapshot.sequence > 0 else { return }
        guard let request = context.requests[id], !request.hasQuestion, request.steering == snapshot,
              var items = request.followUps else { throw SteeringChanged() }
        try snapshot.validateDevices(in: self)
        var lastPending: Int?
        for i in items.indices where items[i].display.mode == .steer && items[i].display.status == .received {
            let item = items[i].display
            items[i].display.continued = item.sequence == snapshot.sequence ? true : nil
            lastPending = item.sequence
        }
        guard let lastPending else { return }
        context.requests[id]?.followUps = items
        try markSteering(id, through: lastPending, as: .applied)
        revise()
    }
}
