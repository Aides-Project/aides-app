import AidesCore
import AidesExecution
import Foundation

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
              let chat = state.app.chats.first(where: { $0.id == claim.chatID }),
              let message = chat.messages.first(where: claim.run.matches), !SubagentMessage.declined(message.text),
              let materials = try state.reviewedResearchMaterials(pin), materials.count == 2,
              !HomeComparison.hasAdditionalSources(message.text, originals: materials.map(\.text)) else {
            throw ObsoleteAttempt()
        }
        let originals = ServerState.researchBlocks(materials)
        let calls = state.context.calls.values.filter {
            $0.taskID == claim.run.id && $0.attemptID == claim.owner.attemptID && $0.modelID == pin.modelID
        }
        let rules: String
        var blocks: [ContextBlock]
        switch self {
        case .plan:
            rules = HomeComparison.planner
            blocks = []
        case .check(let team, let job):
            try team.validateReceipt(calls)
            let check = try team.assigned(job)
            guard job.progress.stage == .running, job.result == nil,
                  job.material == .document(materials[check.source - 1].source.id) else { throw ObsoleteAttempt() }
            rules = HomeComparison.instructions + "\n" + check.focus.instruction
            blocks = [originals[check.source - 1]]
        case .answer(let team, let jobs):
            try team.validateReceipt(calls)
            rules = HomeComparison.synthesis(jobs)
            blocks = try team.results(jobs, originals: originals, calls: calls)
            guard let model = state.replyProfile(for: claim.run) else { throw ObsoleteAttempt() }
            let proposed = ModelContext(applicationInstructions: rules,
                currentMessage: .init(role: .user, text: message.text, sourceMessageID: message.id))
                .including(blocks, localOnly: false, removalOrder: [])
            if !jobs.isEmpty, !ContextBudget(model: model, purpose: .reply).accommodates(proposed) {
                blocks = try HomeComparison.compact(jobs, originals: originals)
            }
        }
        return ModelContext(applicationInstructions: rules,
            currentMessage: .init(role: .user, text: message.text, sourceMessageID: message.id))
            .including(blocks, localOnly: false, removalOrder: [])
    }

    func validate(_ policy: DispatchPolicy, in state: ServerState) throws {
        let input = policy.plan.input
        let expected = try context(policy.claim, in: state)
        guard policy.subagentSource == nil, policy.plan.dependencies.scopeRevision ==
            state.context.requests[policy.claim.run.id]?.scope.revision,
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
