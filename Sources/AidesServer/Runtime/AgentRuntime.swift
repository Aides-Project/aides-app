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
    private let started = ContinuousClock.now
    private var firstText: Int?
    private var streamID: UUID?

    init(_ claim: ClaimedReply, gateway: ModelGateway, notifications: ReplyNotifications, registry: ComponentRegistry,
         clock: LookupClock = LookupClock(),
         useLoop: Bool = ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1") {
        self.clock = clock
        self.useLoop = useLoop
        self.claim = claim
        self.gateway = gateway
        self.notifications = notifications
        self.registry = registry
    }

    func run() async -> WorkStatus {
        await notifications.begin(claim.owner, chatID: claim.chatID, origin: claim.origin)
        let outcome: WorkStatus
        do {
            try Task.checkCancellation()
            let state = await gateway.store.snapshot()
            guard let model = state.app.models.first(where: { $0.id == claim.run.modelID }),
                  state.app.canUse(model, interactively: true) else { throw ModelExecutionError.unavailable }
            do { try claim.validate(in: state, model: model) }
            catch let error as StorageError { throw ApprovalExpired(error) }
            let preparation = TurnPreparation(claim: claim, gateway: gateway, registry: registry,
                                              clock: clock, useLoop: useLoop)
            let plan = try await preparation.prepare(model, state: state)
            try await reply(model, plan: plan)
            outcome = .completed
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

    private func reply(_ model: ModelProfile, plan initial: ContextPlan) async throws {
        var plan = initial
        // A private operation can leave a turn even if no excerpt survived
        // fitting. Do not infer preview access from the fitted excerpts alone.
        let snapshot = await gateway.store.snapshot()
        if initial.chartClarification != nil {
            let policy = DispatchPolicy(claim: claim, model: model, plan: initial, registry: registry)
            if snapshot.canClarifyChartLocally(policy) {
                try policy.validate(snapshot)
                let elapsed = elapsedMilliseconds
                try await gateway.store.update { state in
                    try state.completeChartClarification(policy, elapsed: elapsed)
                }
                return
            }
        }
        let privateTurn = snapshot.context.mail[claim.run.id] != nil
        while true {
            try Task.checkCancellation()
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            // A structured provider may omit the header, or start with code.
            // Only the final validated answer can safely expose these replies.
            let previewsText = !privateTurn && !plan.dependencies.mail && plan.presentationOffer == nil &&
                !plan.checksPlainTotal && plan.chartClarification == nil
            let stream = try await notifications.openStream(claim.owner, previewsText: previewsText)
            streamID = stream
            let result: CallResult
            do {
                defer { streamID = nil }
                result = try await gateway.invoke(policy) { [weak self] delta in
                    if previewsText { await self?.append(delta, stream: stream) }
                }
            } catch MLXRuntimeError.contextExceeded {
                firstText = nil
                guard try plan.trimOptional() else { throw MLXRuntimeError.contextExceeded }
                continue
            }
            var trace = plan.trace
            trace.firstTextMilliseconds = firstText ?? elapsedMilliseconds
            let saved = trace
            let coverage = plan.coverage
            do {
                let snapshot = await gateway.store.snapshot()
                try policy.validate(snapshot, verifyFiles: false)
                // Parse once, outside SQLite, against only the final fitted offer.
                // Keep prepared files pinned until commit or rollback completes.
                let prepared = snapshot.prepareReply(claim: policy.claim, result: result, plan: policy.plan,
                                                     workspace: gateway.host.directory)
                defer { withExtendedLifetime(prepared) {} }
                try policy.validate(await gateway.store.snapshot())
                try await gateway.store.update { state in
                    try policy.validate(state, verifyFiles: false)
                    state.context.finalCoverage = (policy.claim.run.id, coverage.verified, coverage.missing)
                    try state.completeReply(policy.claim, model: model, result: result, trace: saved, prepared: prepared)
                }
                await gateway.store.scheduleChatCardExpiry(policy.claim.run.id)
            } catch {
                // Account for a known model result without committing its text to a superseding attempt.
                if error is ObsoleteAttempt || error is ApprovalExpired || error is CancellationError {
                    try? await gateway.account(result, owner: claim.owner)
                }
                throw error
            }
            return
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
        if error is ProjectIO || error is UnconfirmedEffect {
            status = .waiting
            message = "The operation cannot be confirmed. Check the host before starting a new request."
        } else if let failure = error as? ModelExecutionError {
            status = [.rateLimited, .unavailable, .unauthorized].contains(failure) ? .waiting : .failed
            message = failure.errorDescription ?? "The model could not complete the request."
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
            try await gateway.store.update { state in
                if invalid { state.context.checkpointFailure = self.claim.run.id }
                let unknown = state.agentReceipts(self.claim.run.id).contains { ["unknown","dispatching"].contains($0.1["status"]?.text) }
                try state.stopReply(self.claim, status: status,
                                    reason: unknown ? "componentUnknown" : invalid ? "Saved progress is invalid. Review and resend." : message,
                                    needsApproval: requiresApproval)
            }
            return status
        } catch { return .cancelled }
    }
}
