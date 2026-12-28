import AidesCore
import AidesExecution
import Foundation

enum OperationReviewError: Error {
    case timeout, quota
}

/// The operation policy owns the proposal and its authority. The model gateway
/// never calls the operation gateway, opens a tool, or builds a cloud request.
extension ModelGateway {
    func reviewOperation(_ input: OperationReviewInput, claim: ClaimedReply,
                         validate: @escaping @Sendable () async throws -> Void) async throws -> OperationReviewResult {
        let started = ContinuousClock.now
        let deadline = started + OperationReviewRules.deadline
        try Task.checkCancellation()
        try await validate()
        let state = await store.snapshot()
        guard let model = state.app.models.first(where: { $0.id == claim.run.modelID }),
              let chat = state.app.chats.first(where: { $0.id == claim.chatID }),
              let pin = state.context.requests[claim.run.id], pin.basis != nil else { throw ObsoleteAttempt() }
        try claim.validate(in: state, model: model)
        let original = try claim.run.acceptedInput(in: chat, request: pin).message
        let selected = state.operationReviewer
        let artifact = selected.flatMap { LocalModelCatalog.artifacts[$0.model.rawValue] }
        let version = artifact.map { $0.variant.id + "@" + $0.revision } ?? "none"

        func result(_ reason: OperationReviewResult.Reason, _ verdict: OperationReviewRules.Verdict? = nil) -> OperationReviewResult {
            let time = (ContinuousClock.now - started).components
            return OperationReviewResult(decision: verdict?.decision ?? .ask, environment: verdict?.environment ?? .insufficient,
                reason: reason, modelVersion: version, elapsedMS: Int(time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000),
                fingerprint: input.fingerprint, ruleVersion: OperationReviewRules.version)
        }
        guard let context = OperationReviewRules.context(input, original: original.text) else { return result(.insufficient) }
        guard (try? CloudBoundary.validate(context, local: true)) != nil else { return result(.insufficient) }
        guard let selected, let artifact, let profile = state.app.models.first(where: {
            $0.kind == .mlx && $0.supportsLocalReview && $0.model == artifact.variant.id
        }) else { return result(.missingModel) }
        let readiness = await localModels.reviewer.state(for: selected)
        guard readiness == .ready else { return result(readiness == .insufficientMemory ? .memory : .unavailable) }
        let callID = UUID()
        let binding = try OperationReviewCall(id: callID, owner: claim.owner, modelID: profile.id,
            selection: selected, input: input, modelVersion: version)
        let check: @Sendable (ServerState) throws -> Void = { snapshot in
            guard snapshot.operationReviewer == selected, snapshot.app.models.contains(where: {
                $0.id == profile.id && $0.kind == .mlx && $0.model == profile.model && $0.supportsLocalReview
            }) else { throw ObsoleteAttempt() }
            try claim.validate(in: snapshot, model: model)
        }

        // The callback runs only after the actual MLX template fits. The slot
        // is consumed before inference even when no result later arrives.
        let guarded = client.checkingDispatch {
            try Task.checkCancellation()
            try await validate()
            try await store.update { latest in
                guard ContinuousClock.now < deadline else { throw OperationReviewError.timeout }
                try check(latest)
                if let operation = latest.context.requests[claim.run.id]?.projectWork?.operations.first(where: {
                    $0.id == input.operationID
                }) {
                    try latest.checkSteering(claim.run.id, before: operation.action)
                }
                try latest.reserveOperationReview(callID, owner: claim, model: profile.id, binding: binding)
            }
        }
        let output: ModelOutput
        do {
            output = try await Self.beforeReviewDeadline(deadline) {
                var reviewer = profile
                reviewer.contextLength = OperationReviewRules.inputTokens + OperationReviewRules.outputTokens
                return try await localModels.withModel(reviewer) { location in
                    var request = ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                        context: context, maxOutputTokens: OperationReviewRules.outputTokens, localModel: location,
                        requiresCompleteOutput: true, greedyLocalDecoding: true)
                    request.recordsLocalFailureUsage = true
                    let output: ModelOutput
                    do {
                        output = try await guarded.generate(request)
                    } catch let usage as StoppedLocalDraft {
                        try await account(usage, id: callID, owner: claim.owner)
                        throw usage.reachedLimit ? ModelExecutionError.outputLimit : .unexpectedResponse
                    }
                    try await account(CallResult(id: callID, output: output), owner: claim.owner)
                    return output
                }
            }
        } catch OperationReviewError.timeout { return result(.timeout) }
        catch OperationReviewError.quota { return result(.quota) }
        catch MLXRuntimeError.insufficientMemory { return result(.memory) }
        catch MLXRuntimeError.contextExceeded { return result(.insufficient) }
        catch is MLXRuntimeError { return result(.unavailable) }
        catch is ModelExecutionError { return result(.malformed) }

        try Task.checkCancellation()
        try await validate()
        let latest = await store.snapshot()
        try check(latest)
        guard let call = latest.context.calls[callID], call.receivedAt != nil,
              let receipt = call.operationReview, receipt.operationID == input.operationID,
              receipt.fingerprint == input.fingerprint, receipt.selectionID == selected.id,
              try receipt.valid(id: callID, workspace: claim.owner.workspaceID, call: call)
        else { throw ObsoleteAttempt() }
        guard ContinuousClock.now < deadline else { return result(.timeout) }
        guard output.networkBytes == 0, let tokens = output.inputTokens,
              (1...OperationReviewRules.inputTokens).contains(tokens), let generated = output.outputTokens,
              (1...OperationReviewRules.outputTokens).contains(generated) else { return result(.malformed) }
        guard let verdict = OperationReviewRules.parse(output.text, minimum: input.environment) else { return result(.malformed) }
        return result(verdict.reason, verdict)
    }

    static func beforeReviewDeadline(_ deadline: ContinuousClock.Instant,
        perform: @escaping @Sendable () async throws -> ModelOutput) async throws -> ModelOutput {
        guard ContinuousClock.now < deadline else { throw OperationReviewError.timeout }
        return try await withThrowingTaskGroup(of: ModelOutput.self) { group in
            group.addTask { try await perform() }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw OperationReviewError.timeout
            }
            defer { group.cancelAll() }
            guard let output = try await group.next(), ContinuousClock.now < deadline else {
                throw OperationReviewError.timeout
            }
            return output
        }
    }
}
