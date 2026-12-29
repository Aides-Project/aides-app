import AidesCore
import AidesExecution
import Foundation

struct LookupTimedOut: Error {}
private struct ChangedDuringVerification: Error {}

/// The same preparation produces a final answer plan for direct and
/// multi-step replies. All counters, choices and evidence belong to one claim.
struct TurnPreparation: Sendable {
    let claim: ClaimedReply
    let gateway: ModelGateway
    let registry: ComponentRegistry
    let clock: LookupClock
    let useLoop: Bool

    /// A failed or timed-out lookup may still have settled its usage.
    /// Count each dispatched slot in this attempt, regardless of adoption.
    func lookupUsage(in state: ServerState) -> (calls: Int, inputTokens: Int) {
        var usage = (calls: 0, inputTokens: 0)
        for call in state.context.calls.values where call.taskID == claim.owner.taskID &&
            call.attemptID == claim.owner.attemptID && call.purpose == .lookup && call.dispatchedAt != nil {
            usage.calls += 1
            if call.receivedAt != nil { usage.inputTokens += call.inputTokens ?? 0 }
        }
        return usage
    }

    /// Route before opening a model stream or exposing any component tools.
    /// On delivery the transaction itself finishes this claim. The serial
    /// scheduler is free to pick the independent destination task immediately.
    func routeAreaHandoff(_ model: ModelProfile, state: ServerState) async throws -> Bool {
        guard state.context.requests[claim.run.id]?.basis?.blocksDiscovery != true else { return false }
        let operations = OperationGateway(registry: registry)
        let issue: AreaHandoffIntent.Issue
        do {
            guard let proposal = try await operations.proposeHandoff(claim: claim, in: state, host: gateway.host,
                                                                     store: gateway.store) else { return false }
            guard useLoop else { throw AreaHandoffIntent.Issue.unavailable }
            try await deliver(proposal, through: operations, state: state, model: model)
            return true
        } catch is CancellationError { throw CancellationError() }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch let error as ApprovalExpired { throw error }
        catch let problem as AreaHandoffIntent.Issue { issue = problem }
        catch { issue = .unavailable }

        try Task.checkCancellation()
        @Sendable func clarify(_ current: inout ServerState) throws {
            try claim.validate(in: current, model: model)
            guard let chat = current.app.chats.first(where: { $0.id == claim.chatID }),
                  let pin = current.context.requests[claim.run.id], pin.handoffDigest == nil else {
                throw ObsoleteAttempt()
            }
            guard pin.pendingQuestion == nil else { throw SideQuestionPending() }
            let message = try claim.run.acceptedInput(in: chat, request: pin).message
            let chinese = message.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
            let steering = pin.steering
            let response: String
            if steering.sequence == 0 {
                response = issue.message(chinese: chinese)
            } else {
                try steering.validateDevices(in: current)
                // A restriction can stop this handoff locally. Do not mark
                // other amendments applied or infer a replacement action.
                if steering.readOnly, steering.entries.count == 1,
                   pin.followUps?.contains(where: { $0.display.sequence == steering.sequence && $0.questionDelivery == nil }) == true {
                    try current.markSteering(claim.run.id, through: steering.sequence, as: .applied)
                    response = chinese ? "已按追加的限制处理，未发送修改请求。" : "No change request was sent, in line with your update."
                } else {
                    response = chinese ? "收到追加消息后，未发送原修改请求。请在一条新消息中确认对象和完整改动。"
                        : "Your update arrived before the change was sent. Confirm the item and revised action in one new message."
                }
            }
            let revision = current.app.revision
            try current.completeAreaClarification(claim, model: model, question: response)
            try current.confirmMainContinuation(claim.run.id, since: revision)
        }
        do { try await gateway.store.update(clarify) }
        catch is SideQuestionPending {
            guard let question = await gateway.store.snapshot().context.requests[claim.run.id]?.pendingQuestion
            else { throw ObsoleteAttempt() }
            try await gateway.answerQuestion(question, claim: claim, model: model, registry: registry)
            try await gateway.store.update(clarify)
        }
        return true
    }

    /// A new observation may invalidate the search revision without changing
    /// the instruction. While this claim owns the worker the receipt list
    /// can only grow, a queue item can be withdrawn, or one question answered.
    private func deliver(_ proposal: AreaHandoffProposal, through operations: OperationGateway,
                         state: ServerState, model: ModelProfile) async throws {
        let id = claim.run.id
        var seen = state.context.requests[id]?.followUps?.map(\.display.status)
        var candidate = proposal
        while true {
            do {
                _ = try await operations.deliverHandoff(candidate, claim: claim, store: gateway.store)
                return
            } catch is OperationGateway.HandoffNeedsReview {
                var latest = await gateway.store.snapshot()
                guard let request = latest.context.requests[id], request.permitsOriginalHandoff,
                      request.followUps?.map(\.display.status) != seen || request.pendingQuestion != nil
                else { throw AreaHandoffIntent.Issue.unavailable }
                if let question = request.pendingQuestion {
                    try await gateway.answerQuestion(question, claim: claim, model: model, registry: registry)
                    latest = await gateway.store.snapshot()
                }
                seen = latest.context.requests[id]?.followUps?.map(\.display.status)
                guard let fresh = try await operations.proposeHandoff(claim: claim, in: latest, host: gateway.host,
                                                                    store: gateway.store) else {
                    throw AreaHandoffIntent.Issue.unavailable
                }
                var expected = proposal
                expected.searchRevision = fresh.searchRevision
                guard fresh == expected else { throw AreaHandoffIntent.Issue.unavailable }
                candidate = fresh
            }
        }
    }

    private static func noLocalProposal(_ error: Error) -> Bool {
        if case MLXRuntimeError.contextExceeded = error { return true }
        guard let failure = error as? ModelExecutionError else { return false }
        return [.inputLimit, .outputLimit, .unexpectedResponse].contains(failure)
    }

    func prepare(_ model: ModelProfile, state: ServerState) async throws -> ContextPlan {
        // A reviewed two-original comparison never enters discovery, including
        // eager reads, automatic fallback and the ordinary planning catalog.
        if state.context.requests[claim.run.id]?.selection?.delivery != nil {
            return try await prepareInlineComparison(model, state: state)
        }
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        guard let pin = state.context.requests[claim.run.id] else {
            var direct = ContextPlan(purpose: .reply, input: base, trace: .init())
            direct.trace.calls = 1
            if state.context.mail[claim.run.id] == nil {
                direct.selectPresentation(for: model)
            }
            return direct
        }
        if pin.selection?.analysisDocuments != nil {
            // Reject incompatible device actions before any project side
            // effects. Recheck authority and budget at worker dispatch.
            _ = try analysisSources(pin, model: model, state: state)
            if pin.projectWork == nil, pin.editIntent == nil, pin.selection?.analysisConnector == nil {
                return try await analyze(pin, model: model, base: base)
            }
        }
        if pin.selection?.canvasRevision != nil {
            return try state.canvasRevisionPlan(claim: claim, model: model, base: base, directory: gateway.host.directory)
        }
        let latestState: @Sendable () async -> ServerState = { [store = gateway.store] in await store.snapshot() }
        let checkpoint = try await gateway.store.inspect { [claim] state, tx in
            _ = try claim.index(in: state)
            return try TaskLedger(tx).resumeCheckpoint(claim, in: state)
        }
        guard useLoop || pin.projectWork == nil else { throw ProjectIO.unavailable }
        let enabled = (useLoop && pin.basis != nil) || checkpoint != nil
        let operations = OperationGateway(registry: registry)
        let steps = pin.projectWork?.steps ?? []
        var decision = AgentLoop()
        let hasActions = state.agentReceipts(pin.taskID).contains { $0.1["status"] != .string("excerpt") }
        var turn: TurnSession
        do {
            turn = try await TurnSession(pin, latest: latestState, work: claim.run, model: model,
                                         registry: registry, base: base, recovering: checkpoint != nil || hasActions, now: clock.now,
                                         componentStore: enabled ? gateway.store : nil, componentHost: gateway.host)
            if let checkpoint {
                guard let evidence = checkpoint.evidence, let prior = checkpoint.decision,
                      let consumed = checkpoint.accounted, consumed <= state.consumedLookups(for: pin.taskID),
                      checkpoint.device == pin.deviceID, pin.basis != nil else { throw CheckpointError() }
                try await turn.restore(evidence, latest: latestState)
                // A finished read of a withdrawn source does not answer a
                // newly narrowed request. The dispatch ledger retains the budget.
                if !turn.needsReplacementRead || hasActions || pin.projectWork != nil || prior.degraded {
                    decision = prior
                    turn.planningIncomplete = prior.degraded
                }
            }
            if hasActions { try await turn.continueActions(latest: latestState) }
        } catch let error as StorageError { throw ApprovalExpired(error) }

        var edits = try await projectEdits(pin, model: model, message: base.currentMessage, deadline: turn.deadline)
        var jobs = [SubagentJob]()
        if enabled && pin.permitsSubagents && !hasActions && state.context.mail[pin.taskID] == nil {
            let prior = try await gateway.store.hasPriorSubagents(claim)
            turn.allowsDelegation = !prior && model.kind != .mock && !SubagentMessage.declined(base.currentMessage.text)
                && SubagentMessage(base.currentMessage.text).canProject
            if prior {
                decision.finish()
                turn.noteInterruptedTeam()
            }
        }
        var step = 0
        var lookups = edits?.calls ?? 0
        var inputTokens = edits?.tokens ?? 0
        var observation: String?
        var reportVerified = false
        planning: while true {
            try Task.checkCancellation()
            let latest = await latestState()
            if let question = latest.context.requests[claim.run.id]?.pendingQuestion {
                try await gateway.answerQuestion(question, claim: claim, model: model, registry: registry)
                continue planning
            }
            let steering = try turn.syncSteering(in: latest)
            let spent = latest.consumedLookups(for: pin.taskID)
            let book = steps.isEmpty ? nil : try await gateway.store.operationBook(claim)
            // A blocked or refused project operation must never induce a
            // second filesystem action through component or device tools.
            let independentLookup = !steering.noLookup && pin.editIntent == nil && pin.editBlock == nil && turn.needsLookup
            if let book, let plan = pin.projectWork, book.completed < plan.operations.count,
               steering.blocks(plan.operations[book.completed].action),
               book.current?.status != .unknown && book.current?.status != .dispatched {
                observation = try book.observation(for: plan, updates: steering) + "\nRemaining operations were not dispatched after the user narrowed the task."
                break planning
            }
            let action = decision.next(eligible: independentLookup, consumed: spent, reads: turn.reads,
                now: clock.now(), deadline: turn.deadline, steps: steps, completed: book?.verified ?? [],
                paused: book?.current?.status == .pending)
            let until: ContinuousClock.Instant
            switch action {
            case .wait: throw UnconfirmedEffect()
            case .answer:
                if let book, let plan = pin.projectWork {
                    observation = try book.observation(for: plan, updates: steering)
                    // Only after the last step has reopened the approved
                    // report. Interrupted, changed and partial plans stay out.
                    reportVerified = plan.operations.last?.action == .verifyReport &&
                        book.completed == plan.operations.count
                }
                break planning
            case .perform(let id):
                guard let book else { throw CheckpointError() }
                var saved = TaskCheckpoint(claim: claim, step: step + 1)
                saved.evidence = try turn.evidence()
                saved.decision = decision
                saved.accounted = spent
                saved.device = pin.deviceID
                let advanced: Int
                do {
                    advanced = try await operations.perform(id, claim: claim, model: model, gateway: gateway,
                                                            book: book, checkpoint: saved)
                } catch is SteeringChanged { continue planning }
                step += advanced
                // A new dispatch and a verified result each advance the
                // checkpoint once. A reconciled receipt only advances once.
                if advanced == 2, let prior = edits {
                    let corrected = try await correctAfterCheck(id, edits: prior, pin: pin, model: model,
                                                                 message: base.currentMessage, deadline: turn.deadline)
                    lookups += corrected.calls - prior.calls
                    inputTokens += corrected.tokens - prior.tokens
                    edits = corrected
                }
                continue
            case .lookup(let deadline): until = deadline
            }
            turn.recheckTarget(in: await latestState())
            var staged = turn
            // A failed local planning pass has proposed no operation. Preserve
            // already verified sources for a separately validated final reply.
            let readOnly = model.kind == .mlx && pin.projectWork == nil && pin.editIntent == nil && !hasActions &&
                pin.sensitiveReply == nil && !staged.catalog.operations.contains(where: \.mutatingAction)
            let plan: ContextPlan
            do {
                guard case let .request(proposal) = try staged.prepareLookup(model: model) else {
                    turn = staged
                    break planning
                }
                plan = try proposal.incorporating(steering, model: model)
            } catch ModelExecutionError.inputLimit where readOnly {
                try Task.checkCancellation()
                turn.planningIncomplete = true
                break planning
            }
            var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            policy.lookupDeadline = until
            policy.clock = clock
            let phase: TaskPhase
            var reason: ProgressReason?
            var proposing = true
            do {
                let result = try await lookup(policy, deadline: until)
                proposing = false
                try await gateway.account(result, owner: claim.owner)
                inputTokens += result.output.inputTokens ?? 0
                lookups += 1
                if let question = await latestState().context.requests[claim.run.id]?.pendingQuestion {
                    try await gateway.answerQuestion(question, claim: claim, model: model, registry: registry)
                }
                try policy.validate(await latestState())
                // Advance the evidence step only for a current proposal.
                // The durable dispatch above still consumed a call slot.
                turn = staged
                guard clock.now() < until else { throw LookupTimedOut() }
                if !enabled {
                    if try await !turn.consume(result.output.text, latest: latestState) { decision.finish() }
                    continue
                }
                if let proposal = try turn.proposedJobs(result.output.text) {
                    jobs = try await turn.delegate(proposal, latest: latestState, claim: claim)
                    decision.finish()
                    phase = .searching
                } else {
                    let facts = try await turn.evaluate(result.output.text, latest: latestState)
                    if facts.answer {
                        let menu = staged.subagentMenu
                        turn.choseDirectAnswer = !menu.isEmpty &&
                            plan.input.applicationInstructions.hasSuffix(menu) &&
                            (try? SubagentProtocol.object(result.output.text)) == ["action": .string("answer")]
                    }
                    phase = decision.observe(facts)
                    if facts.missing > 0 { reason = .insufficientEvidence }
                }
            } catch is SubagentProtocol.Invalid {
                // An invalid delegation must never induce a fallback read.
                decision.finish()
                turn.planningIncomplete = true
                phase = .gap
                reason = .invalidLookup
            } catch is SteeringChanged {
                // A stale proposal is not a lookup failure and must never
                // trigger the automatic fallback or a fresh grant.
                continue planning
            } catch let error where error is LookupFailure || error is LookupTimedOut ||
                (proposing && readOnly && Self.noLocalProposal(error)) {
                try Task.checkCancellation()
                let latest = await latestState()
                (lookups, inputTokens) = lookupUsage(in: latest)
                do { try policy.validate(latest) }
                catch is SteeringChanged { continue planning }
                turn = staged
                guard decision.beginFallback() else { break }
                turn.planningIncomplete = true
                if !Self.noLocalProposal(error) {
                    do { try await turn.fallback(after: error as? LookupFailure, latest: latestState) }
                    catch is SteeringChanged { continue planning }
                    catch let error as StorageError { throw ApprovalExpired(error) }
                }
                phase = turn.missingCount > 0 ? .gap : .ready
                reason = error is LookupFailure || (error as? ModelExecutionError) == .unexpectedResponse ? .invalidLookup : .limit
            } catch let error as StorageError {
                throw ApprovalExpired(error)
            }
            if enabled {
                let consumed = await gateway.store.snapshot().consumedLookups(for: pin.taskID)
                if !turn.needsLookup || !LookupLimits.permitsCall(after: consumed) { decision.finish() }
                var saved = TaskCheckpoint(claim: claim, step: step + 1)
                saved.evidence = try turn.evidence()
                saved.decision = decision
                saved.accounted = consumed
                saved.device = pin.deviceID
                try await record(saved, turn: turn, phase: phase, reason: reason)
                step += 1
            }
        }
        if !jobs.isEmpty {
            // The finished parent decision and source receipts have been
            // checkpointed. Recovery never replays an uncertain child dispatch.
            try await collaborate(jobs, turn: &turn, model: model, step: step)
            (lookups, inputTokens) = lookupUsage(in: await latestState())
        }
        var review: DocumentReview?
        if pin.selection?.analysisDocuments != nil {
            review = try await analyzeMixed(&turn, model: model, observation: observation, step: &step,
                                            lookups: &lookups, inputTokens: &inputTokens)
        }
        let chinese = base.currentMessage.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        if let result = edits?.observation ?? pin.editBlock?.message(chinese: chinese) {
            turn.items.append(.init(kind: .progress, source: .init(pin.taskID, position: "projectEdits"),
                                    scope: .chat(pin.scope.chatID), label: "Project file editing",
                                    text: result, required: true, localOnly: model.kind.isLocal))
        }
        let finalState = await latestState()
        turn.recheckTarget(in: finalState)
        var final = try reviewedReply(&turn, review: review, model: model, observation: observation,
                                      privateTurn: finalState.context.mail[claim.run.id] != nil)
        final.verifiedReport = reportVerified && lookups == 0 && review == nil
        final.trace.inputTokens = inputTokens
        final.trace.calls = lookups + 1
        return final
    }

    @discardableResult
    func record(_ saved: TaskCheckpoint, turn: TurnSession, phase: TaskPhase, reason: ProgressReason?,
                continuingSubagent: UUID? = nil) async throws -> TaskProgress {
        let stepID = UUID()
        // File validation happens outside SQLite. A concurrent edit triggers
        // dependency revalidation, never a blanket grant from a revision number.
        while true {
            try Task.checkCancellation()
            let snapshot = await gateway.store.snapshot()
            do {
                let access = try TurnAccess(turn.request, state: snapshot, registry: registry, local: turn.local,
                                            validating: turn.consulted)
                try access.validate(turn.consulted, verifyFiles: true, in: snapshot)
            } catch is CancellationError { throw CancellationError() }
            catch { throw ApprovalExpired(error) }
            do {
                return try await gateway.store.recordProgress(claim, stepID: stepID, expectedStep: saved.step - 1,
                    phase: phase, verified: turn.verifiedCount, missing: turn.missingCount,
                    reason: reason, checkpoint: saved, continuingSubagent: continuingSubagent) { state in
                        guard state.app.revision == snapshot.app.revision else { throw ChangedDuringVerification() }
                    }
            } catch is ChangedDuringVerification {
                if clock.now() >= turn.deadline { throw StorageError("The workspace changed. Retry this task.") }
            }
        }
    }

    func lookup(_ policy: DispatchPolicy, deadline: ContinuousClock.Instant) async throws -> CallResult {
        let gateway = self.gateway
        let clock = self.clock
        return try await withThrowingTaskGroup(of: CallResult.self) { group in
            group.addTask {
                let result = try await gateway.invoke(policy)
                if Task.isCancelled {
                    try? await gateway.account(result, owner: policy.claim.owner)
                    throw CancellationError()
                }
                return result
            }
            group.addTask {
                try await clock.sleep(deadline)
                throw LookupTimedOut()
            }
            guard let first = await group.nextResult() else { throw CancellationError() }
            group.cancelAll()
            switch first {
            case .success(let result): return result
            case .failure(let error):
                // The timeout can win just after the provider has checked
                // cancellation. Collect its already-returned receipt during
                // the same structured join, without accepting late content.
                if error is LookupTimedOut, case .success(let late)? = await group.nextResult() {
                    try await gateway.account(late, owner: policy.claim.owner)
                }
                throw error
            }
        }
    }
}
