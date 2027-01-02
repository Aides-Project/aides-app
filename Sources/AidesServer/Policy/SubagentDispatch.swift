import AidesCore
import AidesExecution
import Foundation

/// A host-issued assignment, never decoded from a provider response. A nil
/// child identifies a coordinator turn. The digest commits to the task and
/// versions, without storing instructions, evidence or generated reports.
struct SubagentDispatch: Codable, Equatable, Sendable {
    /// Only the one-shot v1 approval and the inline pair carry a call cap.
    static let callsPerRun = 6

    static func fits(_ input: ModelContext, model: ModelProfile, continuing: Bool = false,
                     reviewedPair: Bool = false) throws -> Bool {
        let budget = ContextBudget(model: model, purpose: .lookup).limit
        let limit = continuing || reviewedPair ? budget : min(16_000, budget)
        return try ContextPurpose.estimatedCost(input.reviewableText()) <= limit
    }

    let id: UUID?
    let round: Int
    let digest: String
    /// Zero is the Home comparison planner, one and two are reviewed originals.
    var researchSource: Int?

    private func valid(for pin: ContextRequest) -> Bool {
        round > 0 && (pin.continuingTeam || round <= (id == nil ? 3 : SubagentProgress.maximumRounds)) &&
            OperationReviewRules.validDigest(digest)
    }

    func validate(_ policy: DispatchPolicy, in state: ServerState) throws {
        let plan = policy.plan
        let input = plan.input
        let task = policy.claim.run.id
        guard let pin = state.context.requests[task] else { throw ObsoleteAttempt() }
        if pin.selection?.delivery != nil {
            guard plan.inlineComparison != nil, round == 1, researchSource == nil,
                  (id == nil) == (policy.subagentSource == nil) else { throw ObsoleteAttempt() }
        }
        guard pin.steering.sequence == 0, pin.pendingQuestion == nil else { throw SteeringChanged() }
        guard valid(for: pin), SubagentGrant.available, pin.permitsSubagents,
              state.context.mail[task] == nil, policy.lookupDeadline != nil,
              plan.purpose == .lookup, plan.sideQuestionID == nil, plan.canvasInput == nil,
              !plan.dependencies.mail, !plan.dependencies.deviceOperation, plan.dependencies.projectTool == nil,
              plan.dependencies.scopeRevision == pin.scope.revision, input.localOnly == policy.model.kind.isLocal,
              input.userUpdates.isEmpty, input.blocks.allSatisfy({ block in
                  block.offers == nil && (block.kind == .progress ||
                      (block.kind == .reference && plan.dependencies.blocks[block.citation]?.isEmpty == false))
              }) else { throw StorageError("The delegated lookup is outside the approved scope.") }
        // A reviewed pair uses its model's input window without acquiring
        // any of the continuing team's additional actions or call slots.
        guard try Self.fits(input, model: policy.model, continuing: pin.continuingTeam,
                            reviewedPair: pin.selection?.delivery?.hasCopyReview == true) else {
            throw ModelExecutionError.inputLimit
        }
        // DispatchPolicy also checks the original message, excludes history,
        // preferences and attachments, and revalidates each source dependency.
    }

    func seal(id call: UUID, record: ModelCallRecord, pin: ContextRequest) throws -> String {
        guard let basis = pin.basis else { throw ObsoleteAttempt() }
        if let researchSource {
            guard let grant = pin.homeResearch, let epoch = grant.sourceEpoch else { throw ObsoleteAttempt() }
            return try TaskBasis.fingerprint([
                "home-comparison/1", call.uuidString, grant.digest, epoch,
                record.taskID.uuidString, record.attemptID.uuidString, record.modelID.uuidString,
                record.purpose.rawValue, basis.originDigest, basis.selectionDigest,
                id?.uuidString ?? "plan", String(round), String(researchSource), digest
            ])
        }
        if pin.continuingTeam {
            return try TaskBasis.fingerprint([
                "subagent/2", call.uuidString, pin.deviceID.uuidString, TaskBasis.fingerprint(pin.scope),
                record.taskID.uuidString, record.attemptID.uuidString, record.modelID.uuidString,
                record.purpose.rawValue, basis.originDigest, basis.selectionDigest,
                TaskBasis.fingerprint(basis.target), TaskBasis.fingerprint(basis.method),
                TaskBasis.fingerprint(pin.credentialRevision), TaskBasis.fingerprint(basis.reviewer),
                id?.uuidString ?? "coordinate", String(round), digest
            ])
        }
        return try TaskBasis.fingerprint([
            "subagent/1", call.uuidString, pin.scope.workspaceID.uuidString,
            record.taskID.uuidString, record.attemptID.uuidString, record.modelID.uuidString,
            record.purpose.rawValue, basis.originDigest, basis.selectionDigest,
            TaskBasis.fingerprint(basis.target), TaskBasis.fingerprint(pin.credentialRevision),
            id?.uuidString ?? "coordinate", String(round), digest
        ])
    }

    /// The lookup and its mandatory local review have separate receipts.
    /// A review cannot consume a remote slot or authorize a different input.
    fileprivate func checkSlot(_ purpose: ContextPurpose, modelID: UUID, pin: ContextRequest,
                               previous: [ModelCallRecord]) throws {
        let reviewer = pin.basis?.reviewer
        let target = purpose == .lookup && modelID == pin.modelID
        let review = purpose == .review && reviewer?.id == modelID && reviewer?.provider.isLocal == true &&
            pin.basis?.target.provider.isLocal == false
        if !pin.continuingTeam {
            var children = Set(previous.compactMap { $0.subagent?.id })
            if let id { children.insert(id) }
            guard previous.lazy.filter({ $0.purpose == purpose }).count < Self.callsPerRun,
                  children.count <= SubagentProgress.maximumCount else {
                throw StorageError("The approved delegated lookup limit was reached.")
            }
        }
        guard valid(for: pin), target || review,
              !previous.contains(where: { call in
                  guard let job = call.subagent, job.id == id, job.round == round else { return false }
                  return call.purpose == purpose || job.digest != digest
              }) else { throw StorageError("Invalid or repeated delegated lookup.") }
    }
}

extension DispatchPolicy {
    func checkSubagentBudget() throws {
        // Home uses a separate research envelope and bypasses
        // SubagentDispatch.validate(_:in:), which checks all other grants.
        guard claim.isHomeResearch else { return }
        guard try SubagentDispatch.fits(plan.input, model: model, reviewedPair: comparison != nil) else {
            throw ModelExecutionError.inputLimit
        }
    }
}

private extension ModelCallRecord {
    func receivedParentPlan(for pin: ContextRequest) -> Bool {
        taskID == pin.taskID && modelID == pin.modelID && purpose == .lookup &&
            format == 1 && subagent == nil && operationReview == nil &&
            dispatchedAt != nil && receivedAt != nil
    }
}

extension ServerState {
    /// Includes uncertain dispatches, cancelled children and prior attempts.
    /// Parent discovery and any local reviews have independent receipts.
    func subagentCalls(_ task: UUID) -> Int {
        context.calls.values.lazy.filter { $0.taskID == task && $0.purpose == .lookup && $0.subagent != nil }.count
    }

    mutating func reserveSubagentCall(_ id: UUID, for claim: ClaimedReply, purpose: ContextPurpose,
                                      modelID: UUID, reviewing: ContextPurpose?, dispatch: SubagentDispatch) throws {
        let task = claim.run.id
        guard let pin = context.requests[task], pin.selection?.delivery == nil, pin.permitsSubagents,
              dispatch.researchSource == nil,
              pin.steering.sequence == 0, pin.pendingQuestion == nil, context.mail[task] == nil,
              pin.scope.workspaceID == claim.owner.workspaceID, pin.taskID == claim.owner.taskID,
              pin.reviewModelID == claim.reviewModelID,
              pin.modelID == claim.run.modelID, pin.attemptID == claim.owner.attemptID,
              (purpose == .lookup && reviewing == nil) || (purpose == .review && reviewing == .lookup),
              // Only v2 can carry a received parent plan across attempts.
              // The gateway also fences each child/coordinator against the
              // journal in this same reservation transaction.
              context.calls.values.contains(where: {
                  $0.receivedParentPlan(for: pin) && (pin.continuingTeam || $0.attemptID == claim.owner.attemptID)
              }) else { throw ObsoleteAttempt() }

        let previous = context.calls.values.filter { $0.taskID == task && $0.subagent != nil }
        try dispatch.checkSlot(purpose, modelID: modelID, pin: pin, previous: previous)
        if purpose == .lookup, pin.basis?.target.provider.isLocal == false, let reviewer = claim.reviewModelID {
            guard previous.contains(where: {
                $0.purpose == .review && $0.modelID == reviewer && $0.attemptID == claim.owner.attemptID &&
                    $0.receivedAt != nil && $0.subagent == dispatch
            }) else { throw ObsoleteAttempt() }
        }
        var call = ModelCallRecord(owner: claim.owner, purpose: purpose, modelID: modelID)
        try call.bindSubagent(dispatch, id: id, pin: pin)
        context.calls[id] = call
        if pin.continuingTeam && dispatch.id != nil { context.teamCharge = id }
    }

    /// Check the immutable grant and receipts, never live source availability.
    /// Revoking a grant later must not prevent reopening the workspace.
    func validateSubagentCalls() throws {
        try validateComparisonCalls()
        var prior = [UUID: [ModelCallRecord]]()
        var continuing = [ContinuingSlot: [ModelCallRecord]]()
        var parentPlans = Set<UUID>()
        var inline = [UUID: [ModelCallRecord]]()
        for (id, call) in context.calls {
            if let seal = call.inlineCapacitySeal {
                guard let pin = context.requests[call.taskID], try call.capacitySeal(id: id, pin: pin) == seal
                else { throw StorageError("Invalid direct comparison receipt.") }
            }
            if context.requests[call.taskID]?.selection?.delivery != nil {
                guard call.dispatchedAt != nil else { throw StorageError("Missing inline dispatch stamp.") }
                inline[call.taskID, default: []].append(call)
            } else if call.inlineResultDigest != nil || call.inlineReviewFor != nil {
                throw StorageError("Missing inline delivery authorization.")
            }
            guard call.subagent != nil || call.subagentSeal != nil else {
                if call.purpose == .lookup, let pin = context.requests[call.taskID],
                   pin.continuingTeam, call.receivedParentPlan(for: pin) {
                    parentPlans.insert(call.taskID)
                }
                continue
            }
            if call.subagent?.researchSource != nil { continue }
            guard let job = call.subagent, call.dispatchedAt != nil, call.format == 1, call.operationReview == nil,
                  let pin = context.requests[call.taskID], pin.basis?.subagentVersion == SubagentGrant.version,
                  try job.seal(id: id, record: call, pin: pin) == call.subagentSeal else {
                throw StorageError("Invalid delegated lookup receipt.")
            }
            if pin.continuingTeam {
                // Index once per slot, rather than rescanning a long team's
                // entire history for every receipt. The attempt is not a
                // key: restarting cannot pay to repeat an already sent job.
                let slot = ContinuingSlot(task: call.taskID, worker: job.id, round: job.round)
                try job.checkSlot(call.purpose, modelID: call.modelID, pin: pin, previous: continuing[slot] ?? [])
                continuing[slot, default: []].append(call)
            } else {
                try job.checkSlot(call.purpose, modelID: call.modelID, pin: pin, previous: prior[call.taskID] ?? [])
                prior[call.taskID, default: []].append(call)
            }
        }
        for (slot, rows) in continuing {
            guard parentPlans.contains(slot.task), let pin = context.requests[slot.task]
            else { throw StorageError("Missing delegated lookup plan.") }
            if pin.basis?.target.provider.isLocal == false, let reviewer = pin.reviewModelID,
               let sent = rows.first(where: { $0.purpose == .lookup }) {
                guard rows.contains(where: {
                    $0.purpose == .review && $0.modelID == reviewer && $0.receivedAt != nil &&
                        $0.attemptID == sent.attemptID && $0.subagent == sent.subagent
                }) else { throw StorageError("Missing delegated lookup review.") }
            }
        }
        for (task, rows) in inline {
            guard let pin = context.requests[task] else { throw ObsoleteAttempt() }
            try validateInlineCalls(rows, pin: pin)
        }
    }
}

private struct ContinuingSlot: Hashable {
    let task: UUID
    let worker: UUID?
    let round: Int
}

private enum InlineCallSlot: Hashable {
    case plan, child(UUID), coordinate, answer
}

extension ServerState {
    /// A timeout still spends the slot. Check immutable receipts as a set:
    /// sibling calls may finish out of order and the journal may reload in
    /// any order. Local reviews use the same slots on a separate model.
    private func validateInlineCalls(_ rows: [ModelCallRecord], pin: ContextRequest) throws {
        let invalid = StorageError("Invalid or repeated inline comparison call.")
        guard let delivery = pin.selection?.delivery, delivery.mode == .inline, pin.homeResearch == nil,
              delivery.isKnownFormat, pin.basisVersion == pin.authorizationVersion,
              let basis = pin.basis, basis.subagentVersion == SubagentGrant.version,
              rows.count <= (delivery.separateChecks ? 8 : 10), Set(rows.map(\.attemptID)).count == 1
        else { throw invalid }
        let reviewer = basis.target.provider.isLocal ? nil : basis.reviewer
        var calls = [InlineCallSlot: ModelCallRecord]()
        var reviews = [InlineCallSlot: ModelCallRecord]()
        var children = Set<UUID>()
        for row in rows {
            guard row.taskID == pin.taskID, row.format == 1, row.operationReview == nil,
                  row.researchResultDigest == nil, row.allowsCombinedQuestion == nil,
                  (row.purpose == .review) == (row.inlineReviewFor != nil) else { throw invalid }
            if let digest = row.inlineResultDigest {
                guard row.purpose == .lookup, row.receivedAt != nil, OperationReviewRules.validDigest(digest)
                else { throw invalid }
            }
            let operation = row.inlineReviewFor ?? row.purpose
            let slot: InlineCallSlot
            if let job = row.subagent {
                guard operation == .lookup, job.researchSource == nil, job.round == 1,
                      OperationReviewRules.validDigest(job.digest) else { throw invalid }
                if let id = job.id {
                    children.insert(id)
                    slot = .child(id)
                } else { slot = .coordinate }
            } else {
                // A direct pair has no planner, not even a local review of one.
                guard row.subagentSeal == nil,
                      operation == .reply || (!delivery.separateChecks && operation == .lookup) else { throw invalid }
                slot = operation == .lookup ? .plan : .answer
            }
            if row.purpose == .review {
                guard let reviewer, reviewer.provider.isLocal, reviewer.id == row.modelID,
                      reviews.updateValue(row, forKey: slot) == nil else { throw invalid }
            } else {
                guard row.modelID == pin.modelID, calls.updateValue(row, forKey: slot) == nil else { throw invalid }
            }
        }
        guard children.count <= 2, (pin.lookupCount ?? 0) == (calls[.plan] == nil ? 0 : 1) else { throw invalid }
        if reviewer != nil {
            for (slot, call) in calls {
                guard let review = reviews[slot], review.receivedAt != nil, review.subagent == call.subagent
                else { throw invalid }
            }
        }
        // History uses the recorded capacity decision, never a recalculation
        // with today's catalog or prompt. A missing planner alone proves nothing.
        if rows.contains(where: { $0.inlineCapacitySeal != nil }) {
            guard !delivery.separateChecks, rows.allSatisfy({
                $0.inlineCapacitySeal != nil && $0.subagent == nil && ($0.inlineReviewFor ?? $0.purpose) == .reply
            }) else { throw invalid }
            return
        }
        // The reviewed delivery and the two ledger rows authorize the pair.
        // Absent child calls can reflect cancellation before dispatch.
        if delivery.separateChecks { return }
        guard !children.isEmpty || calls[.coordinate] != nil || reviews[.coordinate] != nil ||
                calls[.answer] != nil || reviews[.answer] != nil else { return }
        guard let planner = calls[.plan], planner.receivedAt != nil,
              let choice = try InlineComparisonChoice.lookup(digest: planner.inlineResultDigest),
              choice == .team || rows.allSatisfy({ $0.subagent == nil }) else { throw invalid }
    }

    /// Called only within the same reservation transaction as the ledger
    /// checks. Restarting the parent never creates a second delivery budget.
    mutating func reserveInlineCall(_ id: UUID, for claim: ClaimedReply, purpose: ContextPurpose,
                                    modelID: UUID, reviewing: ContextPurpose?, dispatch: SubagentDispatch?) throws {
        let task = claim.run.id
        guard !claim.isHomeResearch, context.calls[id] == nil, var pin = context.requests[task],
              pin.permitsSubagents, pin.modelID == claim.run.modelID, pin.attemptID == claim.owner.attemptID,
              pin.reviewModelID == claim.reviewModelID, context.mail[task] == nil else { throw ObsoleteAttempt() }
        let prior = context.calls.values.filter { $0.taskID == task }
        guard prior.allSatisfy({ $0.attemptID == claim.owner.attemptID && $0.dispatchedAt != nil &&
            $0.purpose != .reply && ($0.inlineReviewFor != .reply || purpose == .reply) })
        else { throw ObsoleteAttempt() }
        var call = ModelCallRecord(owner: claim.owner, purpose: purpose, modelID: modelID)
        call.inlineReviewFor = reviewing
        if let dispatch { try call.bindSubagent(dispatch, id: id, pin: pin) }
        if purpose == .lookup && dispatch == nil {
            guard pin.selection?.delivery?.separateChecks == false,
                  consumedLookups(for: task) == 0 else { throw ObsoleteAttempt() }
            pin.lookupCount = 1
        }
        try validateInlineCalls(prior + [call], pin: pin)
        context.calls[id] = call
        if purpose == .lookup && dispatch == nil { context.requests[task] = pin }
    }
}
