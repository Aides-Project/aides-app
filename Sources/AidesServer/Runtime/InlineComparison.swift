import AidesCore
import AidesExecution
import Foundation

/// The only choices that can leave the planner. The frozen task already
/// determines both inputs, the two checks, and their recipients. A reversed
/// proposal never renumbers the sources or the host's cancellation controls.
enum InlineComparisonChoice: Equatable, Sendable {
    case team, solo

    static let instructions = """
    Inline comparison planner. You see approved comparison metadata only. I1 and I2 are separate originals.
    Decide if independent checks on both would improve coverage or reliability. For a simple comparison,
    dependent work or a need to clarify, answer directly with {"action":"answer"}. For independent checks use
    {"spawn":[{"source":"I1","focus":"requirements"},{"source":"I2","focus":"requirements"}]}.
    Return exactly one JSON object. No goals, tools, text excerpts or answer prose.
    """

    /// Use the same closed grammar at admission to the next stage and when
    /// revalidating its receipt. Unrecognized output never opens a new route.
    static func lookup(digest: String?) throws -> Self? {
        guard let digest else { return nil }
        for action in ["answer", "solo"] {
            if try TaskBasis.fingerprint(["action": CJ.string(action)]) == digest { return .solo }
        }
        for order in [["I1", "I2"], ["I2", "I1"]] {
            let assignments = order.map { CJ.object(["source": .string($0), "focus": .string("requirements")]) }
            if try TaskBasis.fingerprint(["spawn": CJ.array(assignments)]) == digest { return .team }
        }
        return nil
    }
}

extension TurnPreparation {
    func prepareInlineComparison(_ model: ModelProfile, state: ServerState) async throws -> ContextPlan {
        // Do not reconstruct a previous inbox or replay a possibly delivered
        // request. Even an unreturned planner or review consumes this attempt.
        guard useLoop, state.consumedLookups(for: claim.run.id) == 0,
              !state.context.calls.values.contains(where: { $0.taskID == claim.run.id }),
              try await !gateway.store.hasPriorSubagents(claim) else { throw ObsoleteAttempt() }
        try claim.validate(in: state, model: model)
        guard let delivery = state.context.requests[claim.run.id]?.selection?.delivery else { throw ObsoleteAttempt() }
        let parent = try InlineComparisonStep.sessionParent(claim, model: model, in: state)
        let team = SubagentSession(runtime: self, model: model, parent: parent, deadline: clock.now() + .seconds(90))
        let results: [SubagentJob]
        if delivery.separateChecks {
            // Explicitly approved pair. There is no planner reservation or
            // model decision to infer, account for or replay on recovery.
            results = try await team.runInlineChecks(delivery)
        } else {
            switch try await team.inlineChoice(in: state) {
            case .solo: results = []
            case .team: results = try await team.runInlineChecks(delivery)
            }
        }
        try Task.checkCancellation()
        let final = await gateway.store.snapshot()
        try claim.validate(in: final, model: model)
        var plan = try InlineComparisonStep.answer(results).plan(claim, model: model, in: final)
        let usage = lookupUsage(in: final)
        plan.trace.calls = usage.calls + 1
        plan.trace.inputTokens = usage.inputTokens
        return plan
    }
}

extension SubagentSession {
    fileprivate func inlineChoice(in state: ServerState) async throws -> InlineComparisonChoice {
        let proposal = try inlinePolicy(.planning, in: state)
        let output = try await receive(proposal)
        guard let fields = try? SubagentProtocol.object(output) else { throw ModelExecutionError.unexpectedResponse }
        let digest = try TaskBasis.fingerprint(fields)
        guard let decision = try InlineComparisonChoice.lookup(digest: digest) else {
            throw ModelExecutionError.unexpectedResponse
        }
        let live = await store.snapshot()
        try proposal.validate(live)
        guard live.context.calls.values.contains(where: {
            $0.taskID == claim.run.id && $0.attemptID == claim.owner.attemptID && $0.modelID == model.id &&
                $0.purpose == .lookup && $0.subagent == nil && $0.receivedAt != nil && $0.inlineResultDigest == digest
        }) else { throw ObsoleteAttempt() }
        return decision
    }

    func inlinePolicy(_ step: InlineComparisonStep, in state: ServerState) throws -> DispatchPolicy {
        try claim.validate(in: state, model: model)
        let plan = try step.plan(claim, model: model, in: state)
        guard plan.purpose == .lookup, comparison == nil else { throw ObsoleteAttempt() }
        var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: runtime.registry)
        if step.delegated {
            policy.subagent = try step.dispatch(for: plan.input)
            policy.subagentSource = step.source
        }
        policy.clock = runtime.clock
        let limit = step.delegated ? Duration.seconds(35) : LookupLimits.callDuration
        policy.lookupDeadline = min(deadline, runtime.clock.now() + limit)
        try policy.validate(state)
        return policy
    }

    /// No ordinary TurnSession exists in this mode. The two workers use the
    /// same monitored runtime as other checks, with no paging or follow-ups.
    func runInlineChecks(_ delivery: ComparisonDelivery) async throws -> [SubagentJob] {
        try InlineComparisonStep.preflightPair(delivery, origin: claim.origin, model: model)
        let initial = (1...2).map { ordinal in
            SubagentJob(progress: .init(id: UUID(), ordinal: ordinal, local: model.kind.isLocal,
                                         source: .message, sourceOrdinal: ordinal),
                        material: .message, goal: SubagentProtocol.sectionCheck, messageSource: "I\(ordinal)")
        }
        try await store.updateSubagent(claim, event: .spawn(initial.map(\.progress)))
        return try await withThrowingTaskGroup(of: SubagentJob.self) { group in
            for job in initial { group.addTask { try await execute(job) } }
            var jobs = initial
            var received = 0
            while let returned = try await group.next() {
                try Task.checkCancellation()
                let index = returned.progress.ordinal - 1
                guard jobs.indices.contains(index), jobs[index].progress.id == returned.progress.id,
                      !jobs[index].progress.isFinished, returned.progress.isFinished else { throw ObsoleteAttempt() }
                jobs[index] = returned
                received += 1
                guard received == 1, runtime.clock.now() < deadline else { continue }
                let live = try await store.subagents(claim)
                guard live.count == 2, live[index] == returned.progress else { throw ObsoleteAttempt() }
                let pending = 1 - index
                guard !live[pending].isFinished else { continue }

                let command: SubagentProtocol.Instruction
                do {
                    let policy = try inlinePolicy(.coordinate(live), in: await store.snapshot())
                    command = try await coordinationCommand(policy, round: 1)
                } catch let error where error is ApprovalExpired || error is SteeringChanged || error is ObsoleteAttempt {
                    throw error
                } catch {
                    // A late, invalid or timed-out coordinator cannot discard
                    // a valid worker result, issue another check or reopen a job.
                    try Task.checkCancellation()
                    continue
                }
                if case let .cancel(ids) = command, ids == [pending + 1] {
                    try await stop(jobs[pending])
                }
                // Waiting is also the safe default for unsupported commands.
            }
            try Task.checkCancellation()
            guard received == 2, jobs.allSatisfy({ $0.progress.isFinished }) else { throw ObsoleteAttempt() }
            return jobs
        }
    }
}
