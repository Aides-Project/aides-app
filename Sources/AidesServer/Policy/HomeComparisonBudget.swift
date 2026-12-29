import AidesCore
import Foundation

extension ContextRequest {
    // This identity must also be available when reading a closed run, after
    // revocation or while reopening the workspace with the feature disabled.
    var requiresSeparateHomeChecks: Bool {
        basisVersion == 10 && comparisonConsent == .v2 && homeResearch?.delivery?.separateChecks == true
    }
}

extension ServerState {
    /// One reservation per stage. A local review has its own receipt, tied to
    /// the same stage, and can never occupy a provider slot.
    private func checkComparisonCalls(_ rows: [ModelCallRecord], pin: ContextRequest) throws {
        let invalid = StorageError("The comparison request or its authorization changed.")
        let separate = pin.requiresSeparateHomeChecks
        guard let consent = pin.comparisonConsent,
              separate == (pin.homeResearch?.delivery?.separateChecks == true),
              rows.count <= (consent.maximumChildren + (separate ? 1 : 2)) * 2 else { throw invalid }
        var cloud = Set<Int>()
        var reviews = Set<Int>()
        var children = [UUID: Int]()
        let planner = rows.first { $0.purpose == .lookup && $0.subagent?.researchSource == 0 }
        for row in rows {
            guard row.attemptID == pin.attemptID, row.taskID == pin.taskID, row.format == 1,
                  row.operationReview == nil else { throw invalid }
            let slot: Int
            if let job = row.subagent {
                guard let source = job.researchSource, (0...consent.maximumChildren).contains(source),
                      job.round == 1, (job.id == nil) == (source == 0),
                      OperationReviewRules.validDigest(job.digest) else { throw invalid }
                slot = source
                if let id = job.id {
                    guard children.updateValue(source, forKey: id).map({ $0 == source }) ?? true else { throw invalid }
                }
            } else {
                guard row.subagentSeal == nil else { throw invalid }
                slot = consent.additionalRequests
            }
            if separate {
                // No slot zero, even for a local review. One worker may have
                // been stopped while queued. A reply alone is not a pair.
                guard slot != 0 else { throw invalid }
                if row.subagent == nil {
                    guard rows.contains(where: {
                        $0.purpose == .lookup && $0.subagent?.id != nil && $0.dispatchedAt != nil
                    }) else { throw invalid }
                }
            } else if slot != 0 {
                guard planner?.receivedAt != nil, planner?.researchResultDigest != nil else { throw invalid }
            }
            if !separate && (1...consent.maximumChildren).contains(slot) {
                let solo = try TaskBasis.fingerprint(["action": "solo"])
                guard planner?.researchResultDigest != solo else { throw invalid }
            }
            if row.purpose == .review {
                guard let reviewer = pin.basis?.reviewer, reviewer.provider.isLocal, row.modelID == reviewer.id,
                      reviews.insert(slot).inserted else { throw invalid }
            } else {
                guard row.modelID == pin.modelID, row.purpose == (row.subagent == nil ? .reply : .lookup),
                      cloud.insert(slot).inserted else { throw invalid }
                if pin.basis?.reviewer != nil {
                    guard rows.contains(where: {
                        $0.purpose == .review && $0.subagent == row.subagent && $0.receivedAt != nil
                    }) else { throw invalid }
                }
            }
        }
        guard children.count <= consent.maximumChildren else { throw invalid }
    }

    mutating func reserveComparisonCall(_ id: UUID, claim: ClaimedReply, purpose: ContextPurpose,
                                        modelID: UUID, reviewing: ContextPurpose?, dispatch: SubagentDispatch?) throws {
        let task = claim.run.id
        let index = try claim.index(in: self)
        guard let pin = context.requests[task], pin.permitsResearchSubagents,
              pin.attemptID == claim.owner.attemptID, pin.homeResearch?.replyCallID == nil,
              pin.modelID == claim.run.modelID, context.mail[task] == nil else { throw ObsoleteAttempt() }
        let operation: ContextPurpose = dispatch == nil ? .reply : .lookup
        guard (purpose == operation && reviewing == nil) ||
                (purpose == .review && reviewing == operation && modelID == claim.reviewModelID)
        else { throw ObsoleteAttempt() }
        var row = ModelCallRecord(owner: claim.owner, purpose: purpose, modelID: modelID)
        if let dispatch { try row.bindSubagent(dispatch, id: id, pin: pin) }
        let prior = context.calls.values.filter { $0.taskID == task }
        if dispatch != nil, prior.contains(where: { $0.subagent == nil }) { throw ObsoleteAttempt() }
        try checkComparisonCalls(prior + [row], pin: pin)
        context.calls[id] = row
        if purpose == .reply { context.requests[task]?.homeResearch?.replyCallID = id }
        if purpose != .review {
            runs[index].updatedAt = .now
            context.replyRevision = app.revision + 1
            revise()
        }
    }

    func validateComparisonCalls() throws {
        var groups = [UUID: [ModelCallRecord]]()
        for (id, row) in context.calls {
            guard let pin = context.requests[row.taskID], pin.homeResearch?.subagents != nil else {
                guard row.subagent?.researchSource == nil, row.researchResultDigest == nil else {
                    throw StorageError("Missing comparison consent.")
                }
                continue
            }
            guard row.dispatchedAt != nil, try row.subagent?.seal(id: id, record: row, pin: pin) == row.subagentSeal,
                  row.purpose != .reply || pin.homeResearch?.replyCallID == id,
                  row.researchResultDigest == nil || (row.purpose == .lookup && row.receivedAt != nil)
            else { throw StorageError("Invalid comparison receipt.") }
            groups[row.taskID, default: []].append(row)
        }
        for (task, rows) in groups {
            guard let pin = context.requests[task], let grant = pin.homeResearch else { throw ObsoleteAttempt() }
            // Check immutable consent even if access to the originals has
            // since been withdrawn. A closed run needs no live authorization.
            if grant.delivery != nil { try grant.check(pin) }
            try checkComparisonCalls(rows, pin: pin)
        }
    }
}
