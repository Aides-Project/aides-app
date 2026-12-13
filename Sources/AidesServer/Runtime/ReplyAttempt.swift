import AidesCore
import AidesExecution
import Foundation

struct LookupTimedOut: Error {}
private struct ChangedDuringVerification: Error {}

/// No mutable state is reused between claims, including retries of the same task.
actor ReplyAttempt {
    let claim: ClaimedReply
    private let gateway: ModelGateway
    private let notifications: ReplyNotifications
    private let registry: ComponentRegistry
    private let clock: LookupClock
    private let useLoop: Bool
    private let started = ContinuousClock.now
    private var firstText: Int?
    private var inputTokens = 0
    private var lookups = 0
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
            guard let model = state.app.models.first(where: { $0.id == claim.work.modelID }),
                  state.app.canUse(model, interactively: true) else { throw ModelExecutionError.unavailable }
            do { try claim.validate(in: state, model: model) }
            catch let error as StorageError { throw ApprovalExpired(error) }
            let plan = try await prepare(model, state: state)
            try await reply(model, plan: plan)
            outcome = .completed
        } catch is CancellationError {
            // User cancellation already committed. Interrupted claims are recovered at startup.
            outcome = .cancelled
        } catch is ObsoleteAttempt {
            outcome = .cancelled
        } catch {
            outcome = await fail(error)
        }
        streamID = nil
        await notifications.end(claim.owner, status: outcome)
        return outcome
    }

    private func prepare(_ model: ModelProfile, state: ServerState) async throws -> ContextPlan {
        let base = try ChatContextPreparation.prepare(work: claim.work, model: model, snapshot: state)
        guard let pin = state.context.requests[claim.work.id] else {
            return ContextPlan(purpose: .reply, input: base, trace: .init())
        }
        let latestState: @Sendable () async -> ServerState = { [store = gateway.store] in await store.snapshot() }
        let checkpoint = try await gateway.store.inspect { [claim] state, tx in
            _ = try claim.index(in: state)
            return try TaskLedger(tx).checkpoint(claim)
        }
        let enabled = (useLoop && pin.basis != nil) || checkpoint != nil
        var decision = ReadOnlyLoop()
        var turn: TurnSession
        do {
            turn = try await TurnSession(pin, latest: latestState, work: claim.work, model: model,
                                         registry: registry, base: base, recovering: checkpoint != nil, now: clock.now)
            if let checkpoint {
                guard let evidence = checkpoint.evidence, let prior = checkpoint.decision,
                      let consumed = checkpoint.accounted, consumed <= state.consumedLookups(for: pin.taskID),
                      checkpoint.device == pin.deviceID, pin.basis != nil else { throw CheckpointError() }
                try await turn.restore(evidence, latest: latestState)
                decision = prior
            }
        } catch let error as StorageError { throw ApprovalExpired(error) }

        var step = 0
        while true {
            try Task.checkCancellation()
            let spent = await gateway.store.snapshot().consumedLookups(for: pin.taskID)
            guard case let .lookup(until) = decision.next(eligible: turn.needsLookup, consumed: spent,
                reads: turn.reads, now: clock.now(), deadline: turn.deadline) else { break }
            let plan = try turn.plan(.lookup, model: model)
            var policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            policy.lookupDeadline = until
            policy.clock = clock
            let phase: TaskPhase
            var reason: ProgressReason?
            do {
                let result = try await lookup(policy, deadline: until)
                try await gateway.account(result, owner: claim.owner)
                inputTokens += result.output.inputTokens ?? 0
                lookups += 1
                try policy.validate(await latestState())
                guard clock.now() < until else { throw LookupTimedOut() }
                if !enabled {
                    if try await !turn.consume(result.output.text, latest: latestState) { decision.finish() }
                    continue
                }
                let facts = try await turn.evaluate(result.output.text, latest: latestState)
                phase = decision.observe(facts)
                if facts.missing > 0 { reason = .insufficientEvidence }
            } catch let error where error is LookupFailure || error is LookupTimedOut {
                let latest = await latestState()
                try policy.validate(latest)
                guard decision.beginFallback() else { break }
                do { try await turn.fallback(latest: latestState) }
                catch let error as StorageError { throw ApprovalExpired(error) }
                lookups = latest.context.calls.values.filter {
                    $0.attemptID == claim.owner.attemptID && $0.purpose == .lookup && $0.dispatchedAt != nil
                }.count
                phase = turn.missingCount > 0 ? .gap : .ready
                reason = error is LookupTimedOut ? .limit : .invalidLookup
            } catch let error as StorageError {
                throw ApprovalExpired(error)
            }
            if enabled {
                let consumed = await gateway.store.snapshot().consumedLookups(for: pin.taskID)
                if !turn.needsLookup || consumed >= 3 || turn.reads >= 6 { decision.finish() }
                var saved = TaskCheckpoint(claim: claim, step: step + 1)
                saved.evidence = try turn.evidence()
                saved.decision = decision
                saved.accounted = consumed
                saved.device = pin.deviceID
                try await record(saved, turn: turn, phase: phase, reason: reason)
                step += 1
            }
        }
        var final = try turn.plan(.reply, model: model)
        final.trace.inputTokens = inputTokens
        final.trace.calls = lookups + 1
        return final
    }

    private func record(_ saved: TaskCheckpoint, turn: TurnSession, phase: TaskPhase, reason: ProgressReason?) async throws {
        let stepID = UUID()
        // File validation happens outside SQLite. A concurrent edit triggers
        // dependency revalidation, never a blanket grant from a revision number.
        while true {
            try Task.checkCancellation()
            let snapshot = await gateway.store.snapshot()
            do {
                let access = try TurnAccess(turn.request, state: snapshot, registry: registry, local: turn.local,
                                            validating: turn.consulted)
                try access.validate(turn.consulted, verifyFiles: true)
            } catch is CancellationError { throw CancellationError() }
            catch { throw ApprovalExpired(error) }
            do {
                _ = try await gateway.store.recordProgress(claim, stepID: stepID, expectedStep: saved.step - 1,
                    phase: phase, verified: turn.verifiedCount, missing: turn.missingCount,
                    reason: reason, checkpoint: saved) { state in
                        guard state.app.revision == snapshot.app.revision else { throw ChangedDuringVerification() }
                    }
                return
            } catch is ChangedDuringVerification {
                if clock.now() >= turn.deadline { throw StorageError("The workspace changed. Retry this task.") }
            }
        }
    }

    private func lookup(_ policy: DispatchPolicy, deadline: ContinuousClock.Instant) async throws -> CallResult {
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
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private func reply(_ model: ModelProfile, plan initial: ContextPlan) async throws {
        var plan = initial
        while true {
            let stream = try await notifications.openStream(claim.owner)
            streamID = stream
            let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
            let result: CallResult
            do {
                result = try await gateway.invoke(policy) { [weak self] delta in
                    await self?.append(delta, stream: stream)
                }
            } catch MLXRuntimeError.contextExceeded {
                streamID = nil
                firstText = nil
                guard try plan.trimOptional() else { throw MLXRuntimeError.contextExceeded }
                continue
            }
            streamID = nil
            var trace = plan.trace
            trace.firstTextMilliseconds = firstText ?? elapsedMilliseconds
            trace.calls = lookups + 1
            let saved = trace
            let coverage = plan.coverage
            do {
                try policy.validate(await gateway.store.snapshot())
                try await gateway.store.update { state in
                    try policy.validate(state, verifyFiles: false)
                    state.context.finalCoverage = (policy.claim.work.id, coverage.verified, coverage.missing)
                    try state.completeReply(policy.claim, model: model, result: result, trace: saved)
                }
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
        if firstText == nil { firstText = elapsedMilliseconds }
        await notifications.append(delta, owner: claim.owner, stream: stream)
    }

    private func fail(_ error: any Error) async -> WorkStatus {
        let status: WorkStatus
        let message: String
        if let failure = error as? ModelExecutionError {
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
                if invalid { state.context.checkpointFailure = self.claim.work.id }
                try state.stopReply(self.claim, status: status,
                                    reason: invalid ? "Saved progress is invalid. Review and resend." : message,
                                    needsApproval: requiresApproval)
            }
            return status
        } catch { return .cancelled }
    }
}
