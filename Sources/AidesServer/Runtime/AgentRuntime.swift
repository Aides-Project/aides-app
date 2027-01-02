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
            let state = await gateway.store.snapshot()
            guard let model = state.replyProfile(for: claim.run),
                  state.app.canUse(model, interactively: true) else { throw ModelExecutionError.unavailable }
            do { try claim.validate(in: state, model: model) }
            catch let error as StorageError { throw ApprovalExpired(error) }
            let request = state.context.requests[claim.run.id]
            let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry,
                                              clock: clock, useLoop: useLoop)
            if request?.selection?.areaChange != nil {
                guard useLoop, !claim.isHomeResearch, claim.run.handoffID == nil else {
                    throw ApprovalExpired(StorageError("The change request is no longer available."))
                }
                try await OperationGateway(registry: registry).deliverAreaChange(claim, model: model, store: gateway.store)
                outcome = .completed
            } else if let request, request.selection?.chatBrowse != nil {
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
            } else {
                #if DEBUG
                if model.kind == .mock { ContextFixtureTiming.prepare.record(model.model) }
                #endif
                var ceiling: ContextBudget.LocalCeiling?
                if model.kind == .mlx,
                   request?.basis?.defaultTools == true || request?.continuingTeam == true,
                   let variant = await gateway.localModels.variant(for: model.model) {
                    ceiling = .init(id: model.id, variant: model.model, window: variant.contextLength)
                }
                try await ContextBudget.$localCeiling.withValue(ceiling) {
                    var continuation: TurnPreparation.Continuation?
                    let plan = try await preparation.prepare(model, state: state, continuation: &continuation)
                    try await reply(model, plan: plan, continuation: continuation)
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
            let session = SubagentSession(runtime: preparation, model: model, parent: original)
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

    private func canRetireAfterPlanning(_ initial: ContextPlan, _ pin: ContextRequest?, in state: ServerState) -> Bool {
        if (pin?.lookupCount ?? 0) == 0 {
            return initial.trace.calls == 1 && initial.dependencies.lookup.isEmpty
        }
        // Multiple drafts can be superseded on the same task. A positive
        // aggregate does not establish that every lookup has settled.
        guard let pin, let spent = pin.lookupCount, spent > 0, pin.attemptID == claim.owner.attemptID,
              pin.queuedAfter == nil, pin.selection == nil, pin.handoffDigest == nil,
              pin.editBlock == nil, pin.editWaitID == nil, pin.needsNewApproval != true,
              let basis = pin.basis, basis.agentVersion == 1, basis.operationGrants == nil,
              basis.lookupScope?.canDiscover == true, !basis.isolated, initial.fittedReads == nil,
              initial.trace.calls > 1, initial.trace.calls - 1 == spent, initial.trace.inputTokens > 0 else { return false }
        var settled = 0
        for call in state.context.calls.values where call.taskID == pin.taskID && call.purpose == .lookup {
            guard call.attemptID == claim.owner.attemptID, call.modelID == pin.modelID,
                  call.subagent == nil, call.dispatchedAt != nil, call.receivedAt != nil,
                  call.inputTokens != nil, call.outputTokens != nil else { return false }
            settled += 1
        }
        guard settled == spent else { return false }
        // These describe availability, not evidence or an operation. Keep
        // every dependency for the normal policy checks on the new draft.
        return initial.dependencies.lookup.allSatisfy { use in
            switch use {
            case .memoryAvailable, .historyAvailable, .document(_, _, .directory), .skill(_, _, .directory): true
            default: false
            }
        }
    }

    private func reply(_ model: ModelProfile, plan initial: ContextPlan,
                       continuation: TurnPreparation.Continuation? = nil) async throws {
        var base = initial
        var plan = initial
        var lookup = continuation
        var offeredFor: SteeringSnapshot?
        while true {
            try Task.checkCancellation()
            let current = await gateway.store.snapshot()
            let pin = current.context.requests[claim.run.id]
            let updates = pin?.steering ?? .init()
            if let pin, pin.permitsLookupContinuation, var active = lookup,
               updates != active.turn.request.steering {
                // The last answer decision belonged to a different question.
                // Keep the original task, budget, receipts and checkpoint
                // position. Retire stale page proofs before fitting any frame.
                do { try claim.validate(in: current, model: model) }
                catch let error as StorageError { throw ApprovalExpired(error) }
                _ = try active.turn.syncSteering(in: current)
                active.listFeedback = nil
                lookup = active
                let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry,
                                                  clock: active.clock, useLoop: useLoop)
                do { base = try await preparation.prepare(model, state: current, continuation: &lookup) }
                catch is SteeringChanged { continue }
                plan = base
                firstText = nil
                // A second supplement, cancellation or revocation may have
                // arrived while the model was deciding whether to look again.
                continue
            }
            if plan.steering != updates {
                firstText = nil
                var adjusted = base
                if updates.excludesHistory { try adjusted.removePriorContext() }
                plan = try adjusted.incorporating(updates, model: model)
            }
            if useLoop, let pin, pin.ordinaryHostOffer != nil, offeredFor != updates,
               offeredFor == nil || pin.mayReofferHost(in: current) {
                offeredFor = updates
                let loop = AgentToolLoop(claim: claim, model: model, gateway: gateway, registry: registry)
                do {
                    if let (result, policy) = try await loop.ordinary(pin, base: plan, web: web,
                                                                     terminal: terminal ?? HostTerminal(),
                                                                     continuation: &lookup) {
                        try await finish(result, policy: policy)
                        return
                    }
                } catch is SteeringChanged {
                    // The live host session is closed. Never replay a command
                    // or carry its approval over to a new proposal.
                    firstText = nil
                    continue
                }
            }
            // A later read may add a revocable source to a previously public
            // draft. Re-evaluate preview eligibility on every replacement.
            let privateTurn = base.inlineComparison != nil || base.input.blocks.contains { $0.citation == "checks" } ||
                pin?.usesPreferredName == true || current.context.mail[claim.run.id] != nil ||
                base.dependencies.uses.contains { use in
                    switch use {
                    case .document(_, _, let access): access != .directory
                    case .workspace(let source): source.kind == .document || source.kind == .file
                    default: false
                    }
                }
            let policy = try DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry).metered(in: current)
            // A structured provider may omit the header, or start with code.
            // Only the final validated answer can safely expose these replies.
            let previewsText = !privateTurn && !plan.dependencies.mail && plan.presentationOffer?.allowsTextPreview != false
            // Never interrupt planning, tools, private deliveries, a separate
            // question or a negotiated response to hurry a replacement.
            let canRetire = previewsText && model.kind == .mlx && plan.purpose == .reply &&
                plan.sideQuestionID == nil && plan.canvasInput == nil && plan.input.attachments.isEmpty &&
                plan.verifiedIDs.isEmpty &&
                !plan.dependencies.deviceOperation && pin?.deviceTurn?.action == nil && pin?.deviceTurn?.target == nil &&
                plan.dependencies.projectTool == nil && plan.dependencies.serviceReceipt == nil &&
                claim.run.operationSeal == nil && claim.run.editSeal == nil && !claim.run.approvedCloud &&
                pin?.projectWork == nil && pin?.editIntent == nil && pin?.sensitiveReply == nil &&
                pin?.basis?.attachmentDigest == nil && canRetireAfterPlanning(base, pin, in: current)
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
                try await finish(result, policy: policy)
                return
            } catch is SteeringChanged {
                // Superseded deliveries still count. Only the current
                // generation can decide what to read next or finish.
                firstText = nil
                continue
            } catch MLXRuntimeError.contextExceeded {
                firstText = nil
                guard try plan.trimOptional() else { throw MLXRuntimeError.contextExceeded }
                continue
            }
        }
    }

    private func finish(_ result: CallResult, policy: DispatchPolicy) async throws {
        do {
            let snapshot = await gateway.store.snapshot()
            try policy.validate(snapshot, verifyFiles: false)
            let (prepared, _) = try await snapshot.checkedReply(
                claim: claim, result: result, plan: policy.plan, workspace: gateway.host.directory,
                compile: CanvasRunner.checkSyntax
            )
            defer { withExtendedLifetime(prepared) {} }
            let current = await gateway.store.snapshot()
            try policy.validate(current)
            var trace = policy.plan.trace
            trace.firstTextMilliseconds = firstText ?? elapsedMilliseconds
            let saved = trace
            let coverage = policy.plan.coverage
            let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry,
                                              clock: clock, useLoop: useLoop)
            try await gateway.store.update { state in
                try policy.validate(state, verifyFiles: false)
                state.context.finalCoverage = (policy.claim.run.id, coverage.verified, coverage.missing)
                var finalTrace = saved
                if policy.plan.steering.sequence > 0 {
                    // The host step counts receipts, not model calls. One
                    // proposal may have several results. Recount the actual
                    // dispatches, including the current reply exactly once.
                    if policy.plan.ordinaryToolStep != nil {
                        let usage = preparation.lookupUsage(in: state)
                        finalTrace.calls = usage.calls + 1
                        finalTrace.inputTokens = usage.inputTokens
                    }
                    for (id, call) in state.context.calls where id != result.id &&
                        call.taskID == policy.claim.run.id && call.attemptID == policy.claim.owner.attemptID &&
                        call.purpose == .reply && call.modelID == policy.model.id && call.receivedAt != nil {
                        finalTrace.calls += 1
                        finalTrace.inputTokens += call.inputTokens ?? 0
                    }
                }
                if policy.plan.steering.sequence > 0 {
                    state.context.requests[policy.claim.run.id]?.steeredReplyID = result.id
                }
                try state.completeReply(policy.claim, model: policy.model, result: result, trace: finalTrace,
                                        history: policy.plan.input.history, prepared: prepared)
                DocumentReplay.finish(id: result.id, in: &state)
            }
            await gateway.store.scheduleChatCardExpiry(policy.claim.run.id)
        } catch {
            // Accounting is idempotent for each handoff, including a result
            // that became stale during compilation or the receipt check.
            if error is ObsoleteAttempt || error is ApprovalExpired || error is CancellationError || error is SteeringChanged {
                try? await gateway.account(result, owner: claim.owner)
            }
            throw error
        }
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
        if error is ExecutionBudgetExceeded {
            status = .waiting
            message = ExecutionBudgetExceeded.notice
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
            if await gateway.store.snapshot().context.requests[claim.run.id]?.requiresFreshTeamReview == true {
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
