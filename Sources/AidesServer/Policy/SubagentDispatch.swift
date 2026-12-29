import AidesCore
import AidesExecution
import Foundation

/// A host-issued assignment, never decoded from a provider response. A nil
/// child identifies a coordinator turn. The digest commits to the task and
/// versions, without storing instructions, evidence or generated reports.
struct SubagentDispatch: Codable, Equatable, Sendable {
    static let callsPerRun = 6
    let id: UUID?
    let round: Int
    let digest: String
    /// Zero is the Home comparison planner, one and two are reviewed originals.
    var researchSource: Int?

    private var valid: Bool {
        (1...(id == nil ? 3 : SubagentProgress.maximumRounds)).contains(round) &&
            OperationReviewRules.validDigest(digest)
    }

    func validate(_ policy: DispatchPolicy, in state: ServerState) throws {
        let plan = policy.plan
        let input = plan.input
        let task = policy.claim.run.id
        guard let pin = state.context.requests[task] else { throw ObsoleteAttempt() }
        guard pin.steering.sequence == 0, pin.pendingQuestion == nil else { throw SteeringChanged() }
        guard valid, SubagentGrant.available, pin.permitsSubagents,
              state.context.mail[task] == nil, policy.lookupDeadline != nil, policy.refinement == nil,
              plan.purpose == .lookup, plan.sideQuestionID == nil, plan.canvasInput == nil,
              !plan.dependencies.mail, !plan.dependencies.deviceOperation, plan.dependencies.projectTool == nil,
              plan.dependencies.scopeRevision == pin.scope.revision, input.localOnly == policy.model.kind.isLocal,
              input.userUpdates.isEmpty, input.blocks.allSatisfy({ block in
                  block.offers == nil && (block.kind == .progress ||
                      (block.kind == .reference && plan.dependencies.blocks[block.citation]?.isEmpty == false))
              }) else { throw StorageError("The delegated lookup is outside the approved scope.") }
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
        var children = Set(previous.compactMap { $0.subagent?.id })
        if let id { children.insert(id) }
        guard valid, target || review, previous.lazy.filter({ $0.purpose == purpose }).count < Self.callsPerRun,
              children.count <= SubagentProgress.maximumCount,
              !previous.contains(where: { call in
                  guard let job = call.subagent, job.id == id, job.round == round else { return false }
                  return call.purpose == purpose || job.digest != digest
              }) else { throw StorageError("Invalid or repeated delegated lookup, or the call limit was reached.") }
    }
}

extension DispatchPolicy {
    func checkSubagentBudget() throws {
        let limit = min(16_000, ContextBudget(model: model, purpose: .lookup).limit)
        guard try ContextPurpose.estimatedCost(plan.input.reviewableText()) <= limit else {
            throw ModelExecutionError.inputLimit
        }
    }
}

extension ServerState {
    /// Includes uncertain dispatches, cancelled children and prior attempts.
    /// Ordinary discovery retains its existing, independent three-call limit.
    func subagentCalls(_ task: UUID) -> Int {
        context.calls.values.lazy.filter { $0.taskID == task && $0.purpose == .lookup && $0.subagent != nil }.count
    }

    mutating func reserveSubagentCall(_ id: UUID, for claim: ClaimedReply, purpose: ContextPurpose,
                                      modelID: UUID, reviewing: ContextPurpose?, dispatch: SubagentDispatch) throws {
        let task = claim.run.id
        guard let pin = context.requests[task], pin.permitsSubagents,
              dispatch.researchSource == nil,
              pin.steering.sequence == 0, pin.pendingQuestion == nil, context.mail[task] == nil,
              pin.modelID == claim.run.modelID, pin.attemptID == claim.owner.attemptID,
              (purpose == .lookup && reviewing == nil) || (purpose == .review && reviewing == .lookup),
              context.calls.values.contains(where: {
                  $0.taskID == task && $0.attemptID == claim.owner.attemptID && $0.modelID == pin.modelID &&
                      $0.purpose == .lookup && $0.subagent == nil && $0.receivedAt != nil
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
    }

    /// Check the immutable grant and receipts, never live source availability.
    /// Revoking a grant later must not prevent reopening the workspace.
    func validateSubagentCalls() throws {
        try validateComparisonCalls()
        var prior = [UUID: [ModelCallRecord]]()
        for (id, call) in context.calls where call.subagent != nil || call.subagentSeal != nil {
            if call.subagent?.researchSource != nil { continue }
            guard let job = call.subagent, call.dispatchedAt != nil, call.format == 1, call.operationReview == nil,
                  let pin = context.requests[call.taskID], pin.basis?.subagentVersion == SubagentGrant.version,
                  try job.seal(id: id, record: call, pin: pin) == call.subagentSeal else {
                throw StorageError("Invalid delegated lookup receipt.")
            }
            try job.checkSlot(call.purpose, modelID: call.modelID, pin: pin, previous: prior[call.taskID] ?? [])
            prior[call.taskID, default: []].append(call)
        }
    }
}
