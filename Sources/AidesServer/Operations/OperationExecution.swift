import AidesCore
import Foundation

/// Only private, authenticated receipts can supply these facts. New adapters
/// return bounded observations. No stdout, script body or host path is replayed.
extension OperationBook {
    var verified: Set<UUID> {
        Set(entries.filter { $0.status == .verified }.map { $0.operation.id })
    }

    /// Describe the sealed target and the goal in effect at dispatch, even
    /// when an older operation is reconciled after an amendment. Raw follow-up
    /// sequence numbers also count questions and queue entries, so use the
    /// same order as the updates actually sent to the model.
    func observation(for plan: ProjectAuthority, updates: SteeringSnapshot) throws -> String {
        guard try TaskBasis.fingerprint(plan) == seal else { throw CheckpointError() }
        return try entries.prefix(completed).map { entry in
            let fact: String
            switch entry.operation.action {
            case .inspect: fact = "Inspected the authorized check.sh copy."
            case .validate:
                let code = entry.exitCode ?? -1
                fact = "Project check \(code == 0 ? "passed" : "failed"), exit \(code), captured \(entry.outputBytes ?? 0) bytes."
            case .createReport:
                fact = "Created \(try entry.operation.target(in: plan)) without overwriting any file."
            case .verifyReport:
                fact = "Reopened \(try entry.operation.target(in: plan)) and verified its identity and content."
            }
            guard let sequence = entry.goalSequence else { return "Unversioned receipt. " + fact }
            if sequence == 0 { return "Dispatched for the original request. " + fact }
            guard let index = updates.entries.firstIndex(where: { $0.sequence == sequence }) else {
                throw CheckpointError()
            }
            return "Dispatched after user update \(index + 1). " + fact
        }.joined(separator: "\n")
    }
}

extension ProjectAuthority {
    var steps: [AgentLoop.Step] {
        operations.enumerated().map { index, op in
            .init(id: op.id, requires: Set(operations.prefix(index).map(\.id)))
        }
    }
}

extension Policy {
    /// A verdict is evidence, never permission. Process execution remains
    /// human-reviewed in delegated mode. Only a deterministic new report with
    /// an explicit positive, exact user command can qualify for delegation.
    func reviewRule(_ result: OperationReviewResult, for proposal: ProjectProposal, original: String) -> OperationRule {
        guard proposal.rule == .localReview else { return proposal.rule }
        guard result.fingerprint == proposal.fingerprint, result.ruleVersion == OperationReviewRules.version
        else { return .blocked }
        if result.decision == .deny { return .blocked }
        guard result.decision == .allow, result.reason == .consistent, result.environment == .native,
              proposal.record.operation.action == .createReport, proposal.record.operation.environment == .native,
              ["Run check.sh and create \(proposal.target)", "运行 check.sh 并新建 \(proposal.target)"].contains(original)
        else { return .human }
        return .routine
    }
}

extension OperationGateway {
    private func authorize(_ proposal: ProjectProposal, prior: OperationEntry?, claim: ClaimedReply,
                           model: ModelProfile, gateway: ModelGateway) async throws -> OperationEntry {
        let state = await gateway.store.snapshot()
        try validateProject(proposal, claim: claim, model: model, in: state)
        var entry = proposal.record
        if let prior {
            guard prior.operation == entry.operation, prior.fingerprint == entry.fingerprint,
                  prior.payloadDigest == entry.payloadDigest else { throw ProjectIO.changed }
            if prior.status == .approved {
                guard let device = prior.approver, let expires = prior.expires, expires > Date() else {
                    throw ProjectIO.changed
                }
                try state.requirePairedDevice(device)
                entry.approver = device
                entry.expires = expires
                entry.review = prior.review
                return entry
            }
            guard entry.operation.action.retryableRead && prior.status == .dispatched else { throw UnconfirmedEffect() }
        }
        var rule = proposal.rule
        var reason = proposal.record.operation.environment == .linuxVM ? "manual" : "ask"
        if rule == .localReview {
            guard let chat = state.app.chats.first(where: { $0.id == claim.chatID }) else { throw ObsoleteAttempt() }
            let original = try claim.run.acceptedInput(in: chat, request: state.context.requests[claim.run.id]).message.text
            let input: OperationReviewInput
            if entry.operation.action == .validate {
                input = .init(operationID: entry.operation.id, fingerprint: entry.fingerprint, action: .runProcess,
                    target: "check.sh", parameters: ["system POSIX sh", "-eu", "isolated temporary working directory"],
                    impact: "Execute the selected immutable script offline with no project writes or environment values.",
                    permissionGap: "one isolated execution", source: .user, environment: .seatbelt,
                    evidence: proposal.payload.count <= 768 ? String(data: proposal.payload, encoding: .utf8) : nil)
            } else {
                input = .init(operationID: entry.operation.id, fingerprint: entry.fingerprint, action: .createReport,
                    target: proposal.target, parameters: ["project root", "no overwrite"],
                    impact: "Create one Markdown report containing exit status, sizes and digests. No raw tool output.",
                    permissionGap: "one new file", source: .user, environment: .native)
            }
            let result = try await gateway.reviewOperation(input, claim: claim) {
                try validateProject(proposal, claim: claim, model: model, in: await gateway.store.snapshot())
            }
            entry.review = .init(model: result.modelVersion, rules: result.ruleVersion,
                                 decision: result.decision, reason: result.reason, milliseconds: result.elapsedMS)
            rule = policy.reviewRule(result, for: proposal, original: original)
            reason = result.decision == .allow ? "reviewSuggested" : "reviewUnavailable"
        }
        guard rule == .routine else {
            entry.status = rule == .blocked ? .denied : .pending
            entry.reason = rule == .blocked ? "denied" : reason
            entry.expires = rule == .blocked ? nil : Date().addingTimeInterval(OperationLimits.approvalLifetime)
            try await gateway.store.pause(claim, entry: entry, model: model)
            if rule == .blocked { throw OperationStopped() }
            throw ApprovalWait()
        }
        return entry
    }

    /// The transaction before the effect records its stable ID. The second
    /// transaction publishes a receipt, checkpoint and progress atomically.
    func perform(_ id: UUID, claim: ClaimedReply, model: ModelProfile, gateway: ModelGateway,
                 book: OperationBook, checkpoint: TaskCheckpoint) async throws -> Int {
        let state = await gateway.store.snapshot()
        guard let pin = state.context.requests[claim.run.id], let plan = pin.projectWork,
              let op = plan.operations.first(where: { $0.id == id }) else { throw CheckpointError() }
        if book.current?.status != .unknown && book.current?.status != .dispatched {
            try state.checkSteering(claim.run.id, before: op.action)
        } else if op.action.retryableRead && pin.steering.blocks(op.action) {
            throw UnconfirmedEffect()
        }
        let binding = try policy.current(pin, in: state)
        if op.action == .validate && binding.binding.platform == .untrustedMac {
            // The Mac payload cannot run inside a Linux guest. Preserve an
            // explicit stop with no script dispatch and no approval capability.
            let scope = try policy.scope(for: pin, in: state)
            let fingerprint = try TaskBasis.fingerprint([book.seal, op.id.uuidString, binding.digest])
            let blocked = OperationEntry(operation: op, fingerprint: fingerprint, payloadDigest: binding.digest,
                payloadBytes: 0, status: .denied, reason: "requiresMacIsolation", attempt: claim.owner.attemptID)
            try await gateway.store.pause(claim, entry: blocked, model: model)
            record(.init(scope: scope, id: id, action: op.action.rawValue, fingerprint: fingerprint,
                         outcome: .denied, target: plan.project))
            throw ApprovalWait()
        }
        let proposal = try proposal(op, pin: pin, book: book, state: state)
        func audit(_ outcome: OperationAudit.Outcome) {
            record(.init(scope: proposal.scope, id: id, action: op.action.rawValue, fingerprint: proposal.fingerprint,
                         outcome: outcome, target: plan.project))
        }
        let store = gateway.store
        func commit(_ entry: OperationEntry, checkpoint: TaskCheckpoint) async throws {
            let verified = book.completed + (entry.status == .verified ? 1 : 0)
            _ = try await store.recordProgress(claim, stepID: UUID(), expectedStep: checkpoint.step - 1,
                phase: entry.status == .verified ? .verified : entry.status == .denied ? .adjusted : .searching,
                verified: verified, missing: plan.operations.count - verified,
                checkpoint: checkpoint, operation: entry) { snapshot in
                    try validateProject(proposal, claim: claim, model: model, in: snapshot, files: false)
                    if entry.status == .dispatched {
                        try snapshot.checkSteering(claim.run.id, before: op.action)
                    }
                    if let actor = entry.approver, entry.status == .dispatched {
                        try snapshot.requirePairedDevice(actor)
                        guard (entry.expires ?? .distantPast) > Date() else { throw ProjectIO.changed }
                    }
                }
        }
        if let prior = book.current, [.dispatched, .unknown].contains(prior.status), !op.action.retryableRead {
            do {
                let recovered = try reconcile(proposal, prior: prior)
                try await commit(recovered, checkpoint: checkpoint)
                audit(.completed)
                return 1
            } catch {
                if prior.status == .dispatched {
                    var unknown = prior
                    unknown.attempt = claim.owner.attemptID
                    unknown.finish(.unknown, reason: "unknown")
                    try await store.pause(claim, entry: unknown, model: model)
                    throw ApprovalWait()
                }
                throw UnconfirmedEffect()
            }
        }
        let dispatch: OperationEntry
        do { dispatch = try await authorize(proposal, prior: book.current, claim: claim, model: model, gateway: gateway) }
        catch {
            if !(error is ApprovalWait) { audit(.denied) }
            throw error
        }
        try await commit(dispatch, checkpoint: checkpoint)
        audit(.allowed)
        var result: OperationEntry
        do {
            result = try await executeProject(proposal, claim: claim, model: model, store: store,
                                              manager: SandboxManager(), dispatched: dispatch)
        } catch is SteeringChanged {
            // This error is emitted exclusively before launch. No dispatched
            // process or native operation is reclassified on return.
            result = dispatch
            result.finish(.denied, reason: "steeredBeforeLaunch")
        } catch is CancellationError { throw CancellationError() }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch {
            audit(.failed)
            var failure = dispatch
            let uncertain = op.action == .createReport && (error as? ProjectIO) != .collision
            failure.finish(uncertain ? .unknown : .failed, reason: uncertain ? "unknown" : "unavailable")
            try await store.pause(claim, entry: failure, model: model)
            if uncertain { throw ApprovalWait() }
            throw OperationStopped()
        }
        #if DEBUG
        // Fault injection is restricted to an explicitly configured mock server.
        if model.kind == .mock, op.action == .createReport,
           ProcessInfo.processInfo.environment["AIDES_TEST_CRASH_AFTER_REPORT"] == "1" {
            _exit(86)
        }
        #endif
        var next = TaskCheckpoint(claim: claim, step: checkpoint.step + 1)
        next.decision = checkpoint.decision
        next.evidence = checkpoint.evidence
        next.device = checkpoint.device
        next.accounted = checkpoint.accounted
        try await commit(result, checkpoint: next)
        audit(result.status == .verified ? .completed : .denied)
        return 2
    }
}
