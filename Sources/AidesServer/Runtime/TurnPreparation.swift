import AidesCore
import AidesExecution
import Foundation

struct LookupTimedOut: Error {}

extension ExecutionTokenUsage {
    /// Keep a whole reply reservation when the user set an explicit limit.
    /// Without a priced completion, unused estimates never count as credit.
    func needsFinalAnswer(reviewWindow: Int, proposedCalls: Int = 1) throws -> Bool {
        guard let remaining else { return false }
        guard proposedCalls > 0, reviewWindow >= 0, window > 0, remaining >= window,
              remaining - window >= reviewWindow else { throw ExecutionBudgetExceeded() }
        // Reserve the entire chosen batch plus a final answer. Division
        // avoids overflow for an untrusted count or a very large limit.
        return remaining / (window + reviewWindow) <= proposedCalls
    }
}

extension ClaimedReply {
    func reserveFinalAnswer(in state: ServerState, for model: ModelProfile, proposedCalls: Int = 1) throws -> Bool {
        guard let request = state.context.requests[run.id],
              request.selection?.executionTokenLimit != nil else { return false }
        let balance = try state.executionTokenUsage(for: run.id, modelID: model.id, purpose: .reply)
        let review = try model.kind.isLocal ? 0 : reviewModelID.map {
            try request.executionWindow(modelID: $0, purpose: .review, operationReview: false)
        } ?? 0
        return try balance.needsFinalAnswer(reviewWindow: review, proposedCalls: proposedCalls)
    }
}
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

    private static func noLocalProposal(_ error: Error) -> Bool {
        if case MLXRuntimeError.contextExceeded = error { return true }
        guard let failure = error as? ModelExecutionError else { return false }
        return [.inputLimit, .outputLimit, .unexpectedResponse].contains(failure)
    }

    /// Live only. Never serialize host output or rebuild an authority from it.
    struct Continuation: Sendable {
        var turn: TurnSession
        let step: Int
        let clock: LookupClock
        var listFeedback: AgentLoop.TeamFeedback?
    }

    func prepare(_ model: ModelProfile, state: ServerState) async throws -> ContextPlan {
        var unused: Continuation?
        return try await prepare(model, state: state, continuation: &unused)
    }

    func prepare(_ model: ModelProfile, state: ServerState, continuation: inout Continuation?,
                 feedback: [ContextBlock] = []) async throws -> ContextPlan {
        let active = continuation
        continuation = nil
        guard state.context.requests[claim.run.id]?.pendingQuestion == nil else { throw ObsoleteAttempt() }
        // A reviewed two-original comparison never enters discovery, including
        // eager reads, automatic fallback and the ordinary planning catalog.
        if state.context.requests[claim.run.id]?.selection?.delivery != nil {
            return try await prepareInlineComparison(model, state: state)
        }
        let base = try active?.turn.base ?? ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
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
        let checkpoint = active != nil ? nil : try await gateway.store.inspect { [claim] state, tx in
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
        if let active {
            guard enabled, pin.ordinaryHostOffer != nil, pin.basis?.defaultTools == true,
                  pin.taskID == active.turn.request.taskID, pin.attemptID == active.turn.request.attemptID,
                  pin.steering == active.turn.request.steering, state.context.mail[pin.taskID] == nil
            else { throw ObsoleteAttempt() }
            turn = active.turn
            decision.listFeedback = active.listFeedback
        } else {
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
                    decision.teamFeedback = prior.teamFeedback
                    decision.listFeedback = prior.listFeedback
                }
                if hasActions { try await turn.continueActions(latest: latestState) }
            } catch let error as StorageError { throw ApprovalExpired(error) }
        }

        let edits = try await projectEdits(pin, model: model, message: base.currentMessage)
        var jobs = [SubagentJob]()
        if enabled && pin.permitsSubagents && !hasActions && state.context.mail[pin.taskID] == nil {
            if pin.continuingTeam {
                jobs = try await resumeTeam(turn: &turn, model: model)
            }
            if !jobs.isEmpty {
                decision.finish()
            } else {
                let prior = try await gateway.store.hasPriorSubagents(claim)
                turn.allowsDelegation = !prior && model.kind != .mock
                if prior {
                    decision.finish()
                    turn.noteInterruptedTeam()
                }
            }
        }
        var step = active?.step ?? 0
        let settled = active.map { _ in lookupUsage(in: state) }
        var lookups = settled?.calls ?? edits?.calls ?? 0
        var inputTokens = settled?.inputTokens ?? edits?.tokens ?? 0
        var observation: String?
        var reportVerified = false
        planning: while true {
            try Task.checkCancellation()
            let latest = await latestState()
            guard latest.context.requests[claim.run.id]?.pendingQuestion == nil else { throw ObsoleteAttempt() }
            let priorSteering = turn.request.steering
            let steering = try turn.syncSteering(in: latest)
            let repairingList = decision.listFeedback == .pending
            if repairingList && (turn.listCorrection == nil || steering != priorSteering || steering.noLookup) {
                // A restarted or amended attempt cannot establish that a new
                // proposal still targets exactly the offered batch.
                turn.planningIncomplete = true
                break planning
            }
            if try claim.reserveFinalAnswer(in: latest, for: model) {
                turn.planningIncomplete = turn.needsLookup
                break planning
            }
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
                now: clock.now(), deadline: clock.now() + LookupLimits.callDuration, steps: steps, completed: book?.verified ?? [],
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
                continue
            case .lookup(let deadline): until = deadline
            }
            turn.recheckTarget(in: await latestState())
            var staged = turn
            staged.correctTeamFormat = decision.teamFeedback == .pending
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
                plan = try proposal.incorporating(steering, model: model).includingFeedback(feedback, model: model)
            } catch ModelExecutionError.inputLimit where readOnly {
                try Task.checkCancellation()
                turn.planningIncomplete = true
                break planning
            }
            var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            policy.timeLookup(until: until, clock: clock, continuing: pin.permitsContinuedPlanning)
            let phase: TaskPhase
            var reason: ProgressReason?
            var proposing = true
            do {
                let result = try await lookup(policy, deadline: until)
                proposing = false
                try await gateway.account(result, owner: claim.owner)
                inputTokens += result.output.inputTokens ?? 0
                lookups += 1
                let after = await latestState()
                guard after.context.requests[claim.run.id]?.pendingQuestion == nil else { throw ObsoleteAttempt() }
                try policy.validate(after)
                // Advance the evidence step only for a current proposal.
                // The durable dispatch above still consumed a call slot.
                turn = staged
                try policy.checkDeadline()
                if policy.localLookupWatch != nil { turn.beginReadWindow() }
                if !enabled {
                    if try await !turn.consume(result.output.text, latest: latestState) { decision.finish() }
                    continue
                }
                if decision.teamFeedback == .pending { decision.teamFeedback = .spent }
                if repairingList { decision.listFeedback = .spent }
                let menu = turn.subagentMenu
                let localDocuments = model.kind == .mlx && !menu.isEmpty && !turn.mappedDocuments.isEmpty &&
                    plan.input.applicationInstructions.contains(menu)
                let apiCheckEach = model.kind == .openAI && !menu.isEmpty && !turn.apiCheckDocuments.isEmpty &&
                    plan.input.applicationInstructions.contains(menu)
                if localDocuments { turn.deliveredDocumentMenu = true }
                if localDocuments, (try? SubagentProtocol.object(result.output.text)) == ["action": .string("display")] {
                    // A request for the optional reply syntax ends planning.
                    // The ordinary fitted-source eligibility checks still apply.
                    turn.choseDirectAnswer = true
                    decision.finish()
                    phase = turn.missingCount > 0 ? .gap : .ready
                    if turn.missingCount > 0 { reason = .insufficientEvidence }
                } else if pin.continuingTeam, !menu.isEmpty,
                          SubagentProtocol.invalidChoiceEnvelope(result.output.text,
                              documents: localDocuments ? turn.mappedDocuments : [],
                              checkEach: apiCheckEach || (localDocuments && turn.offersCheckEach)) {
                    // Failure precedes both interpreters. Discard the whole
                    // frame, including any ambiguously repeated assignment.
                    guard decision.teamFeedback == nil, result.output.text.utf8.count <= 4096
                    else { throw SubagentProtocol.Invalid() }
                    decision.teamFeedback = .pending
                    phase = .gap
                    reason = .invalidLookup
                } else if let proposal = try turn.proposedJobs(result.output.text, documentMenuDelivered: localDocuments,
                                                               apiCheckEachDelivered: apiCheckEach) {
                    jobs = try await turn.delegate(proposal, latest: latestState, claim: claim)
                    try await validateTeam(&jobs, turn: &turn, model: model)
                    decision.finish()
                    phase = .searching
                } else {
                    let canCorrect = decision.listFeedback == nil && !pin.permitsSubagents
                    #if DEBUG
                    let facts = try await ModelGateway.$currentCallID.withValue(result.id) {
                        try await turn.evaluate(result.output.text, latest: latestState, correctingLists: canCorrect)
                    }
                    #else
                    let facts = try await turn.evaluate(result.output.text, latest: latestState, correctingLists: canCorrect)
                    #endif
                    turn.listCorrection = nil
                    if facts.answer {
                        turn.choseDirectAnswer = !menu.isEmpty &&
                            (localDocuments || plan.input.applicationInstructions.hasSuffix(menu)) &&
                            (try? SubagentProtocol.object(result.output.text)) == ["action": .string("answer")]
                        turn.chosePlainDocumentReply = localDocuments && turn.choseDirectAnswer
                    }
                    phase = decision.observe(facts)
                    if facts.missing > 0 { reason = .insufficientEvidence }
                }
            } catch let problem as TurnSession.ListCorrection {
                // The rejected frame is accounted. The next proposal, if
                // affordable, has to pass full validation from scratch.
                decision.listFeedback = .pending
                turn.listCorrection = problem
                phase = .gap
                reason = .invalidLookup
            } catch is SubagentProtocol.Invalid {
                // An invalid delegation must never induce a fallback read.
                decision.finish()
                turn.planningIncomplete = true
                phase = .gap
                reason = .invalidLookup
            } catch is SteeringChanged {
                if repairingList {
                    turn.planningIncomplete = true
                    break planning
                }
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
                if !repairingList && !Self.noLocalProposal(error) {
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
                if pin.continuingTeam && !jobs.isEmpty { saved.teamJobs = jobs }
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
        let chinese = pin.componentLocale?.lowercased().hasPrefix("zh") == true
        if let result = edits?.observation ?? pin.editBlock?.message(chinese: chinese) {
            turn.items.append(.init(kind: .progress, source: .init(pin.taskID, position: "projectEdits"),
                                    scope: .chat(pin.scope.chatID), label: "Project file editing",
                                    text: result, required: true, localOnly: model.kind.isLocal))
        }
        let finalState = await latestState()
        turn.recheckTarget(in: finalState)
        turn.confirmedNoAssistants = pin.continuingTeam && finalState.noAssistantLaunchRecorded(pin.taskID)
        var final = try reviewedReply(&turn, review: review, model: model, observation: observation,
                                      privateTurn: finalState.context.mail[claim.run.id] != nil)
        final.verifiedReport = reportVerified && lookups == 0 && review == nil
        final.trace.inputTokens = inputTokens
        final.trace.calls = lookups + 1
        if enabled, pin.ordinaryHostOffer != nil, pin.basis?.defaultTools == true,
           turn.needsLookup, !turn.planningIncomplete, turn.mailSources.isEmpty, turn.serviceReceipt == nil {
            continuation = .init(turn: turn, step: step, clock: clock, listFeedback: decision.listFeedback)
        }
        return final
    }

    @discardableResult
    func record(_ saved: TaskCheckpoint, turn: TurnSession, phase: TaskPhase, reason: ProgressReason?,
                continuingSubagent: UUID? = nil) async throws -> TaskProgress {
        let stepID = UUID()
        let commitBy = clock.now() + LookupLimits.callDuration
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
                if clock.now() >= commitBy { throw StorageError("The workspace changed. Retry this task.") }
            }
        }
    }

    func lookup(_ proposal: DispatchPolicy, deadline: ContinuousClock.Instant) async throws -> CallResult {
        let snapshot = await gateway.store.snapshot()
        if proposal.subagent != nil, try claim.reserveFinalAnswer(in: snapshot, for: proposal.model) {
            throw ExecutionBudgetExceeded()
        }
        let policy = proposal.subagent == nil ? try proposal.metered(in: snapshot) : proposal
        let gateway = self.gateway
        let clock = self.clock
        return try await withThrowingTaskGroup(of: CallResult.self) { group in
            group.addTask {
                let result: CallResult
                if let watch = policy.localLookupWatch {
                    result = try await LocalGenerationProgress.$observer.withValue({ watch.advanced() }) {
                        try await gateway.invoke(policy)
                    }
                } else {
                    result = try await gateway.invoke(policy)
                }
                if Task.isCancelled {
                    try? await gateway.account(result, owner: policy.claim.owner)
                    throw CancellationError()
                }
                return result
            }
            group.addTask {
                if let watch = policy.localLookupWatch {
                    try await watch.waitForInactivity()
                } else {
                    try await clock.sleep(deadline)
                }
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
