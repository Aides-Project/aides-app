import AidesCore
import AidesExecution
import Foundation

extension HomeComparison {
    // Explicit checks use the order approved by the user. A completed
    // answer still needs both journal rows, even after a single stop.
    static func separatePair(_ rows: [SubagentProgress]) -> Bool {
        rows.count == 2 && rows.enumerated().allSatisfy { index, row in
            row.source == .document && !row.local && row.round == 1 && row.continuation == nil &&
                row.ordinal == index + 1 && row.sourceOrdinal == row.ordinal
        }
    }

    static func separateOutcome(_ rows: [SubagentProgress], calls: [ModelCallRecord]) -> Bool {
        let sent = calls.filter { $0.purpose == .lookup }
        guard separatePair(rows), SubagentProgress.valid(rows, status: .completed),
              !sent.isEmpty, sent.count <= rows.count,
              Set(sent.compactMap { $0.subagent?.id }).count == sent.count else { return false }
        for call in sent {
            guard call.dispatchedAt != nil, let assignment = call.subagent,
                  let row = rows.first(where: { $0.id == assignment.id }),
                  row.sourceOrdinal == assignment.researchSource, row.round == assignment.round else { return false }
        }
        return rows.allSatisfy { row in
            row.stage != .completed || sent.contains {
                $0.subagent?.id == row.id && $0.receivedAt != nil && $0.researchResultDigest != nil
            }
        }
    }
}

/// This capability exists only during this attempt. Never accept a raw prompt,
/// a new source, or a child-selected destination from the model.
enum HomeComparisonStep: Sendable {
    case plan
    case check(HomeComparison, SubagentJob)
    case answer(HomeComparison, [SubagentJob])

    var source: Int? {
        switch self {
        case .plan: 0
        case .check(_, let job): job.progress.sourceOrdinal
        case .answer: nil
        }
    }

    var child: UUID? {
        if case .check(_, let job) = self { return job.progress.id }
        return nil
    }

    func context(_ claim: ClaimedReply, in state: ServerState) throws -> ModelContext {
        guard claim.isHomeResearch, let pin = state.context.requests[claim.run.id], pin.permitsResearchSubagents,
              let grant = pin.homeResearch,
              let chat = state.app.chats.first(where: { $0.id == claim.chatID }),
              let message = chat.messages.first(where: claim.run.matches),
              let materials = try state.reviewedResearchMaterials(pin), materials.count == 2 else {
            throw ObsoleteAttempt()
        }
        // Claim validation has already rechecked all recipient restrictions.
        // Reconstruct each projection from the frozen, ordered delivery.
        // The planner can choose an original but cannot choose its audience.
        let delivery = grant.delivery
        let separate = pin.requiresSeparateHomeChecks
        guard separate == (delivery?.separateChecks == true) else { throw ObsoleteAttempt() }
        if let delivery {
            guard delivery.isValid(question: message.text, originals: materials.map(\.text), mode: .home),
                  delivery.question(for: .answer).utf8.elementsEqual(message.text.utf8) else {
                throw ObsoleteAttempt()
            }
        }
        guard let model = state.replyProfile(for: claim.run) else { throw ObsoleteAttempt() }
        let originals = ServerState.researchBlocks(materials)
        let calls = state.context.calls.values.filter {
            $0.taskID == claim.run.id && $0.attemptID == claim.owner.attemptID && $0.modelID == pin.modelID
        }
        let rules: String
        let question: String
        var blocks: [ContextBlock]
        switch self {
        case .plan:
            guard !separate else { throw ObsoleteAttempt() }
            rules = delivery == nil ? HomeComparison.planner : HomeComparison.scopedPlanner
            question = delivery?.question(for: .planning) ?? message.text
            blocks = []
        case .check(let team, let job):
            try team.validateReceipt(calls, separate: separate)
            let check = try team.assigned(job)
            guard job.progress.stage == .running, job.result == nil,
                  job.material == .document(materials[check.source - 1].source.id) else { throw ObsoleteAttempt() }
            rules = HomeComparison.instructions + "\n" + check.focus.instruction
            question = delivery?.question(for: check.source == 1 ? .first : .second) ?? message.text
            blocks = [originals[check.source - 1]]
        case .answer(let team, let jobs):
            try team.validateReceipt(calls, separate: separate)
            if separate {
                guard HomeComparison.separateOutcome(jobs.map(\.progress), calls: calls) else { throw ObsoleteAttempt() }
            }
            question = message.text
            blocks = try team.results(jobs, originals: originals, calls: calls)
            rules = HomeComparison.synthesis(jobs)
            let proposed = ModelContext(applicationInstructions: rules,
                currentMessage: .init(role: .user, text: message.text, sourceMessageID: message.id))
                .including(blocks, localOnly: false, removalOrder: [])
            if !jobs.isEmpty, !ContextBudget(model: model, purpose: .reply).accommodates(proposed) {
                blocks = try HomeComparison.compact(jobs, originals: originals)
                do {
                    return try ComparisonGuidance.input(rules, message: proposed.currentMessage,
                        blocks: blocks, model: model, purpose: .reply)
                } catch ModelExecutionError.inputLimit {
                    blocks = originals + [ComparisonGuidance.Check.omittedReports(HomeComparison.statuses(jobs))]
                }
            }
        }
        return try ComparisonGuidance.input(rules, message: .init(role: .user, text: question, sourceMessageID: message.id),
            blocks: blocks, model: model, purpose: source == nil ? .reply : .lookup,
            reviewedPair: delivery?.hasCopyReview == true)
    }

    func validate(_ policy: DispatchPolicy, in state: ServerState) throws {
        let input = policy.plan.input
        let expected = try context(policy.claim, in: state)
        guard policy.subagentSource == nil, policy.plan.dependencies.scopeRevision ==
            state.context.requests[policy.claim.run.id]?.scope.revision,
            input.currentMessage.sourceMessageID == expected.currentMessage.sourceMessageID,
            input.currentMessage.role == .user,
            input.currentMessage.text.utf8.elementsEqual(expected.currentMessage.text.utf8),
            input.applicationInstructions.utf8.elementsEqual(expected.applicationInstructions.utf8),
            try TaskBasis.fingerprint(input.blocks) == TaskBasis.fingerprint(expected.blocks),
            try input.reviewableText().utf8.elementsEqual(expected.reviewableText().utf8),
            !input.localOnly, input.currentMessage.localOnly != true else { throw ObsoleteAttempt() }
        if let source {
            guard let job = policy.subagent, job.round == 1, job.researchSource == source, job.id == child,
                  policy.lookupDeadline != nil, policy.plan.purpose == .lookup,
                  job.digest == LocalImport.digest(Data(try expected.reviewableText().utf8))
            else { throw ObsoleteAttempt() }
        } else {
            guard policy.plan.purpose == .reply, policy.subagent == nil else { throw ObsoleteAttempt() }
        }
    }

    /// Fence cancellation inside the transaction that charges each slot.
    func checkLedger(_ ledger: TaskLedger, claim: ClaimedReply, in state: ServerState) throws {
        let record = try ledger.parent(claim, in: state)
        let rows = record.display.subagents ?? []
        if state.context.requests[claim.run.id]?.requiresSeparateHomeChecks == true {
            guard record.subagentAttempt == claim.owner.attemptID, HomeComparison.separatePair(rows)
            else { throw ObsoleteAttempt() }
        }
        switch self {
        case .plan:
            guard rows.isEmpty, record.subagentAttempt == nil else { throw ObsoleteAttempt() }
        case .check(_, let job):
            guard rows.count == 2, rows.contains(job.progress) else { throw ObsoleteAttempt() }
        case .answer(_, let jobs):
            guard rows == jobs.map(\.progress) else { throw ObsoleteAttempt() }
        }
    }
}
