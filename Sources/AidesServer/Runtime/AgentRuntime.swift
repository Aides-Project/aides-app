import AidesCore
import AidesExecution
import Foundation

/// No mutable state is reused between claims, including retries of the same task.
actor AgentRuntime {
    let claim: ClaimedReply
    private let gateway: ModelGateway
    private let notifications: ReplyNotifications
    private let registry: ComponentRegistry
    private let clock: LookupClock
    private let useLoop: Bool
    private let web: (any WebAccess)?
    private let terminal: (any TerminalAccess)?
    private let started = ContinuousClock.now
    private var firstText: Int?
    private var streamID: UUID?

    init(_ claim: ClaimedReply, gateway: ModelGateway, notifications: ReplyNotifications, registry: ComponentRegistry,
         clock: LookupClock = LookupClock(),
         useLoop: Bool = ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1",
         web: (any WebAccess)? = nil, terminal: (any TerminalAccess)? = nil) {
        self.web = web
        self.terminal = terminal
        self.clock = clock
        self.useLoop = useLoop
        self.claim = claim
        self.gateway = gateway
        self.notifications = notifications
        self.registry = registry
    }

    func run() async -> WorkStatus {
        await HistoryClassification.$current.withValue(HistoryClassification()) {
            await performAttempt()
        }
    }

    private func performAttempt() async -> WorkStatus {
        await notifications.begin(claim.owner, chatID: claim.chatID, origin: claim.origin)
        let outcome: WorkStatus
        do {
            try Task.checkCancellation()
            var state = await gateway.store.snapshot()
            guard let model = state.replyProfile(for: claim.run),
                  state.app.canUse(model, interactively: true) else { throw ModelExecutionError.unavailable }
            do { try claim.validate(in: state, model: model) }
            catch let error as StorageError { throw ApprovalExpired(error) }
            // Recovery must not repeat tools when an interrupted generation
            // already used the last possible reply reservation.
            let request = state.context.requests[claim.run.id]
            if claim.run.operationSeal != nil || (request?.steering.sequence ?? 0) > 0 || request?.hasQuestion == true {
                guard state.hasReplySlot(claim.run.id) else { throw SteeringLimit() }
            }
            let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry,
                                              clock: clock, useLoop: useLoop)
            if let request, request.selection?.chatBrowse != nil {
                guard useLoop, !claim.isHomeResearch else { throw ObsoleteAttempt() }
                let loop = ChatBrowseLoop(claim: claim, model: model, gateway: gateway, registry: registry)
                try await loop.run(request, in: state)
                outcome = .completed
            } else if let request, request.selection?.agentTools != nil {
                guard useLoop, !claim.isHomeResearch else { throw ObsoleteAttempt() }
                let toolLoop = AgentToolLoop(claim: claim, model: model, gateway: gateway, registry: registry)
                let liveClaim = claim
                let store = gateway.store
                let web = self.web ?? PublicWebClient(authorize: {
                    try Task.checkCancellation()
                    try liveClaim.validate(in: await store.snapshot(), model: model)
                })
                try await toolLoop.run(request, in: state, web: web, terminal: terminal ?? HostTerminal())
                outcome = .completed
            } else if claim.isHomeResearch {
                try await research(model, in: state, preparation: preparation)
                outcome = .completed
            } else if request?.usesPreferredName == true {
                try await reply(model, plan: state.preferredNamePlan(claim, model: model))
                outcome = .completed
            } else if claim.run.handoffID != nil || state.handoff(forTargetTask: claim.run.id) != nil {
                outcome = try await AreaHandoffExecution.run(claim, gateway: gateway, registry: registry)
            } else if let question = state.editInquiryLanguage(claim.run) {
                // Never send a receipt lookup through a provider, autonomous
                // tool loop, operation planner, or component dispatch.
                let current = claim
                try await gateway.store.update { live in
                    try live.completeEditInquiry(current, model: model, language: question)
                }
                outcome = .completed
            } else {
                // A handoff can finish the source without entering prepare.
                // Settle its isolated question before looking for an owner.
                if let question = request?.pendingQuestion {
                    try await gateway.answerQuestion(question, claim: claim, model: model, registry: registry)
                    state = await gateway.store.snapshot()
                }
                if try await !preparation.routeAreaHandoff(model, state: state) {
                    #if DEBUG
                    if model.kind == .mock { ContextFixtureTiming.prepare.record(model.model) }
                    #endif
                    let plan = try await preparation.prepare(model, state: state)
                    try await reply(model, plan: plan)
                }
                outcome = .completed
            }
        } catch is ApprovalWait {
            outcome = .waiting
        } catch is OperationStopped {
            outcome = .failed
        } catch let error as CancellationError {
            // User cancellation has already committed, and shutdown is recovered
            // at startup. A provider can also interrupt its own stream while the
            // worker is still live. Release that claim for an explicit retry.
            outcome = Task.isCancelled ? .cancelled : await fail(error)
        } catch is ObsoleteAttempt {
            // A stale callback owns nothing. A stale permit or review can
            // instead belong to the *current* claim. Release its serial slot.
            // stopReply tests the owner again inside the transaction.
            if (try? claim.index(in: await gateway.store.snapshot())) != nil {
                outcome = await fail(ApprovalExpired(StorageError("The approved sources or connection changed. Review your selection and send a new message.")))
            } else {
                outcome = .cancelled
            }
        } catch {
            outcome = await fail(error)
        }
        streamID = nil
        await notifications.end(claim.owner, status: outcome)
        return outcome
    }

    // A research report is one final text response. Do not enter the tool,
    // preview, steering, side-question or corrective generation loops.
    private func research(_ model: ModelProfile, in state: ServerState, preparation: TurnPreparation) async throws {
        let original = try state.homeResearchPlan(claim, model: model)
        let policy: DispatchPolicy
        if state.context.requests[claim.run.id]?.homeResearch?.subagents != nil {
            guard useLoop else { throw ObsoleteAttempt() }
            let session = SubagentSession(runtime: preparation, model: model, parent: original,
                                          deadline: clock.now() + .seconds(47))
            policy = try await session.compareOriginals(in: state)
        } else {
            policy = DispatchPolicy(claim: claim, model: model, plan: original, registry: registry)
        }
        let plan = policy.plan
        let result = try await gateway.invoke(policy)
        do {
            try await gateway.store.update { live in
                try policy.validate(live)
                try live.completeReply(policy.claim, model: model, result: result, trace: plan.trace)
            }
        } catch {
            // A late result still counts toward usage. Its text is discarded.
            try? await gateway.account(result, owner: claim.owner)
            throw error
        }
    }

    private func canRetireAfterPlanning(_ initial: ContextPlan, _ pin: ContextRequest?) -> Bool {
        if (pin?.lookupCount ?? 0) == 0 {
            return initial.trace.calls == 1 && initial.dependencies.lookup.isEmpty
        }
        // Exclude edits, analysis and other operations first. With one lookup
        // charged in this attempt only a received planning call contributes
        // input tokens to the initial trace. Don't scan the dispatch ledger.
        guard let pin, pin.lookupCount == 1, pin.attemptID == claim.owner.attemptID,
              pin.queuedAfter == nil, pin.selection == nil, pin.handoffDigest == nil,
              pin.editBlock == nil, pin.editWaitID == nil, pin.needsNewApproval != true,
              let basis = pin.basis, basis.agentVersion == 1, basis.operationGrants == nil,
              basis.lookupScope?.canDiscover == true, !basis.isolated, initial.fittedReads == nil,
              initial.trace.calls == 2, initial.trace.inputTokens > 0 else { return false }
        // These describe availability, not evidence or an operation. Keep
        // every dependency for the normal policy checks on the new draft.
        return initial.dependencies.lookup.allSatisfy { use in
            switch use {
            case .memoryAvailable, .historyAvailable, .document(_, _, .directory), .skill(_, _, .directory): true
            default: false
            }
        }
    }

    private func reply(_ model: ModelProfile, plan initial: ContextPlan) async throws {
        var plan = initial
        // A private operation can leave a turn even if no excerpt survived
        // fitting. Do not infer preview access from the fitted excerpts alone.
        let snapshot = await gateway.store.snapshot()
        if (initial.chartClarification != nil || initial.queuedClarification != nil) &&
            snapshot.context.requests[claim.run.id]?.steering.sequence == 0 &&
            snapshot.context.requests[claim.run.id]?.hasQuestion != true {
            let policy = DispatchPolicy(claim: claim, model: model, plan: initial, registry: registry)
            if snapshot.canClarifyLocally(policy) {
                do {
                    try policy.validate(snapshot)
                    let elapsed = elapsedMilliseconds
                    try await gateway.store.update { state in
                        try policy.validate(state, verifyFiles: false)
                        guard state.context.requests[policy.claim.run.id]?.pendingQuestion == nil else { throw SteeringChanged() }
                        try state.completeLocalClarification(policy, elapsed: elapsed)
                    }
                    return
                } catch is SteeringChanged { /* Process the new request below. */ }
            }
        }
        // A preview is readable by paired devices without reopening its
        // sources. Hold revocable document replies for the final live check.
        let privateTurn = initial.inlineComparison != nil || initial.input.blocks.contains { $0.citation == "checks" } ||
            snapshot.context.requests[claim.run.id]?.usesPreferredName == true ||
            snapshot.context.mail[claim.run.id] != nil || initial.dependencies.uses.contains { use in
            switch use {
            case .document(_, _, let access): access != .directory
            case .workspace(let source): source.kind == .document || source.kind == .file
            default: false
            }
        }
        while true {
            try Task.checkCancellation()
            let pin = await gateway.store.snapshot().context.requests[claim.run.id]
            if let question = pin?.pendingQuestion {
                try await gateway.answerQuestion(question, claim: claim, model: model, registry: registry)
                continue
            }
            let updates = pin?.steering ?? .init()
            if plan.steering != updates {
                firstText = nil
                var base = initial
                if updates.excludesHistory { try base.removePriorContext() }
                plan = try base.incorporating(updates, model: model)
            }
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            // A structured provider may omit the header, or start with code.
            // Only the final validated answer can safely expose these replies.
            let previewsText = !privateTurn && !plan.dependencies.mail && plan.presentationOffer == nil &&
                !plan.checksPlainTotal && plan.chartClarification == nil
            // Never interrupt planning, tools, private deliveries, a separate
            // question or a negotiated response to hurry a replacement.
            let canRetire = previewsText && model.kind == .mlx && plan.purpose == .reply &&
                plan.sideQuestionID == nil && plan.canvasInput == nil && plan.input.attachments.isEmpty &&
                plan.verifiedIDs.isEmpty &&
                !plan.dependencies.deviceOperation && pin?.deviceTurn?.action == nil && pin?.deviceTurn?.target == nil &&
                plan.dependencies.projectTool == nil && plan.dependencies.serviceReceipt == nil &&
                claim.run.operationSeal == nil && claim.run.editSeal == nil && !claim.run.approvedCloud &&
                pin?.projectWork == nil && pin?.editIntent == nil && pin?.sensitiveReply == nil &&
                pin?.basis?.attachmentDigest == nil && canRetireAfterPlanning(initial, pin)
            let draft = canRetire ? LocalReplyDraft() : nil
            let stream = try await notifications.openStream(claim.owner, previewsText: previewsText,
                                                            steeringSequence: plan.steering.sequence, localDraft: draft)
            streamID = stream
            do {
                let result: CallResult
                do {
                    defer { streamID = nil }
                    result = try await gateway.invoke(policy, localDraft: draft) { [weak self] delta in
                        if previewsText { await self?.append(delta, stream: stream) }
                    }
                }
                try await finish(result, policy: policy, mayCorrect: true)
                return
            } catch is SideQuestionPending {
                continue
            } catch is SteeringChanged {
                // No restart of the tool loop. The new generation reuses
                // the same verified receipts and consumes a reply slot.
                firstText = nil
                continue
            } catch MLXRuntimeError.contextExceeded {
                firstText = nil
                guard try plan.trimOptional() else { throw MLXRuntimeError.contextExceeded }
                continue
            }
        }
    }

    private func finish(_ result: CallResult, policy: DispatchPolicy, mayCorrect: Bool) async throws {
        do {
            let snapshot = await gateway.store.snapshot()
            try policy.validate(snapshot, verifyFiles: false)
            guard snapshot.context.requests[claim.run.id]?.pendingQuestion == nil else { throw SideQuestionPending() }
            let (prepared, issue) = try await snapshot.checkedReply(
                claim: claim, result: result, plan: policy.plan, workspace: gateway.host.directory,
                compile: CanvasRunner.checkSyntax
            )
            defer { withExtendedLifetime(prepared) {} }
            let current = await gateway.store.snapshot()
            try policy.validate(current)
            if mayCorrect, current.context.requests[claim.run.id]?.hasQuestion != true, let issue,
               let (retry, corrected) = try await correctCanvas(issue, result, policy, current) {
                do {
                    try await gateway.account(result, owner: claim.owner)
                } catch {
                    try? await gateway.account(corrected, owner: claim.owner)
                    throw error
                }
                try await finish(corrected, policy: retry, mayCorrect: false)
                return
            }
            var delivered = policy.plan
            let hasQuestion = current.context.requests[claim.run.id]?.hasQuestion == true
            if hasQuestion { delivered.restrictUpdates(includingQuestion: true) }
            var trace = delivered.trace
            trace.firstTextMilliseconds = firstText ?? elapsedMilliseconds
            let saved = trace
            let coverage = policy.plan.coverage
            let checkLateCorrection = mayCorrect && issue != nil && policy.model.kind == .mlx
            try await gateway.store.update { state in
                try policy.validate(state, verifyFiles: false)
                guard state.context.requests[policy.claim.run.id]?.pendingQuestion == nil else { throw SideQuestionPending() }
                state.context.finalCoverage = (policy.claim.run.id, coverage.verified, coverage.missing)
                var finalTrace = saved
                if checkLateCorrection || policy.plan.steering.sequence > 0 || hasQuestion {
                    // The timer or the post-handoff clock check may have
                    // discarded a known reply. Count the receipt exactly once,
                    // never an unreturned reservation or a previous attempt.
                    for (id, call) in state.context.calls where id != result.id &&
                        call.taskID == policy.claim.run.id && call.attemptID == policy.claim.owner.attemptID &&
                        call.purpose == .reply && call.modelID == policy.model.id && call.receivedAt != nil {
                        finalTrace.calls += 1
                        finalTrace.inputTokens += call.inputTokens ?? 0
                    }
                }
                if policy.plan.steering.sequence > 0 || hasQuestion {
                    state.context.requests[policy.claim.run.id]?.steeredReplyID = result.id
                }
                let revision = state.app.revision
                try state.completeReply(policy.claim, model: policy.model, result: result, trace: finalTrace,
                                        history: policy.plan.input.history, prepared: prepared)
                if hasQuestion { try state.confirmMainContinuation(policy.claim.run.id, since: revision) }
            }
            await gateway.store.scheduleChatCardExpiry(policy.claim.run.id)
        } catch is SideQuestionPending {
            // Do not discard a valid main result for a separate question.
            // Re-check the original claim, evidence and presentation again
            // after the independently verified answer is visible.
            do {
                guard let question = await gateway.store.snapshot().context.requests[claim.run.id]?.pendingQuestion else {
                    throw ObsoleteAttempt()
                }
                _ = try await notifications.openStream(claim.owner, previewsText: false)
                try await gateway.answerQuestion(question, claim: claim, model: policy.model, registry: registry)
                try await finish(result, policy: policy, mayCorrect: false)
            } catch {
                try? await gateway.account(result, owner: claim.owner)
                throw error
            }
        } catch {
            // Accounting is idempotent for each handoff, including a result
            // that became stale during compilation or the bounded correction.
            if error is ObsoleteAttempt || error is ApprovalExpired || error is CancellationError || error is SteeringChanged {
                try? await gateway.account(result, owner: claim.owner)
            }
            throw error
        }
    }

    private func correctCanvas(_ issue: CanvasReplyIssue, _ result: CallResult, _ policy: DispatchPolicy,
                               _ state: ServerState) async throws -> (DispatchPolicy, CallResult)? {
        let deadline = started + .seconds(OperationLimits.activeSeconds)
        guard clock.now() < deadline, claim.run.operationSeal == nil,
              let revised = policy.plan.correctingCanvas(issue, model: policy.model, previous: result),
              state.context.calls.values.filter({ $0.taskID == claim.run.id && $0.purpose == .reply }).count
                < OperationLimits.replies else { return nil }
        var retry = DispatchPolicy(claim: claim, model: policy.model, plan: revised, registry: registry)
        retry.clock = clock
        retry.lookupDeadline = deadline
        _ = try await notifications.openStream(claim.owner, previewsText: false)
        let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry, clock: clock, useLoop: useLoop)
        let response: CallResult
        do {
            response = try await preparation.lookup(retry, deadline: deadline)
        } catch {
            try Task.checkCancellation()
            try policy.validate(await gateway.store.snapshot())
            return nil
        }
        // A delayed timer can lose the task-group race even when the reply
        // already missed its absolute deadline. Never inspect its content.
        guard clock.now() < deadline else {
            try await gateway.account(response, owner: claim.owner)
            return nil
        }
        return (retry, response)
    }

    private var elapsedMilliseconds: Int {
        let d = started.duration(to: .now).components
        return Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
    }

    private func append(_ delta: String, stream: UUID) async {
        guard !Task.isCancelled, !delta.isEmpty, stream == streamID else { return }
        let shown = await notifications.append(delta, owner: claim.owner, stream: stream)
        if shown, streamID == stream, firstText == nil { firstText = elapsedMilliseconds }
    }

    private func fail(_ error: any Error) async -> WorkStatus {
        let status: WorkStatus
        let message: String
        if error is SteeringLimit {
            status = .failed
            message = "The reply limit was reached. Check completed actions before sending any remaining work as a new message."
        } else if error is ProjectIO || error is UnconfirmedEffect {
            status = .waiting
            message = "The operation cannot be confirmed. Check the host before starting a new request."
        } else if let failure = error as? ModelExecutionError {
            status = [.rateLimited, .unavailable, .unauthorized].contains(failure) ? .waiting : .failed
            if failure == .outputLimit, claim.run.operationSeal != nil {
                message = Run.projectReplyOutputLimit
            } else {
                message = failure.errorDescription ?? "The model could not complete the request."
            }
        } else if let local = error as? MLXRuntimeError {
            if case .contextExceeded = local { status = .failed } else { status = .waiting }
            message = local.errorDescription ?? "Local inference failed."
        } else {
            status = .waiting
            message = (error as? ApprovalExpired)?.errorDescription ?? (error as? StorageError)?.errorDescription ??
                "The task could not complete. Check the connection and retry."
        }
        let requiresApproval = error is ApprovalExpired || error is CheckpointError
        let invalid = error is CheckpointError
        do {
            let openedPair: Bool
            if await gateway.store.snapshot().context.requests[claim.run.id]?.hasReviewedTeamInput == true {
                openedPair = try await gateway.store.inspect { _, tx in
                    try TaskLedger(tx).summary(self.claim.run.id)?.subagentAttempt != nil
                }
            } else { openedPair = false }
            return try await gateway.store.update { state in
                if self.claim.isHomeResearch {
                    let reason: String
                    if state.researchDelivery(self.claim.run.id).requestsSent > 0 {
                        // Only a definite failure can disambiguate a dispatch
                        // with no saved output. A broken stream cannot.
                        switch error as? ModelExecutionError {
                        case .rejected, .inputLimit, .outputLimit, .rateLimited, .unauthorized:
                            reason = Run.researchResponseFailed
                        default:
                            reason = "Research dispatch began, but no report could be verified."
                        }
                    } else {
                        reason = "The research question could not be sent."
                    }
                    try state.stopReply(self.claim, status: .failed, reason: reason)
                    return WorkStatus.failed
                }
                if openedPair || state.retryRequiresNewMessage(self.claim.run.id) {
                    try state.stopReply(self.claim, status: .failed, reason: RunSummary.reselectForNewMessage)
                    return WorkStatus.failed
                }
                if invalid { state.context.checkpointFailure = self.claim.run.id }
                let unknown = state.agentReceipts(self.claim.run.id).contains { ["unknown","dispatching"].contains($0.1["status"]?.text) }
                try state.stopReply(self.claim, status: status,
                                    reason: unknown ? "componentUnknown" : invalid ? "Saved progress is invalid. Review and resend." : message,
                                    needsApproval: requiresApproval)
                return status
            }
        } catch { return .cancelled }
    }
}

private extension ContextPlan {
    /// A narrower update applies even when the reply was fitted before
    /// admission. Refit the dependencies and discard presentation fallbacks
    /// with the same removal rules as a template retry, never re-run tools.
    mutating func removePriorContext() throws {
        let conflict = ApprovalExpired(StorageError("The task used prior context. Review the sources and send a new message."))
        // A lookup result may already depend on the prior exchange. Removing
        // its citation alone cannot establish an independent answer.
        guard dependencies.explicitReference == nil,
              !dependencies.lookup.union(dependencies.mandatory).contains(where: { use in
                  switch use {
                  case .history, .taskQuote, .recentChoice, .selectedMessage, .note, .historyAvailable, .memoryAvailable: true
                  case .workspace(let source): source.kind == .memory || source.kind == .message
                  default: false
                  }
              }) else { throw conflict }
        while !input.history.isEmpty || !input.excerpts.isEmpty ||
                input.blocks.contains(where: { $0.kind == .history || $0.kind == .memory }) {
            guard try trimOptional() else { throw conflict }
        }
    }
}
