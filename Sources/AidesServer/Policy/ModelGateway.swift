import AidesCore
import AidesExecution
import Foundation

struct ModelGateway: Sendable {
    let host: Host
    let store: StateStore<ServerState>
    let chatGPT: ChatGPTConnection
    let localModels: LocalModelLibrary
    let client: ModelClient
    #if DEBUG
    // Synthetic in-process receivers can correlate a frame with its own
    // ledger entry. No payload, credential or timestamp matching is needed.
    @TaskLocal static var currentCallID: UUID?
    @TaskLocal static var observeStop: (@Sendable (UUID, String) -> Void)?
    @TaskLocal static var observeLocal: (@Sendable (UUID, ModelContext, Int, String?) -> Void)?
    @TaskLocal static var observeAPI: (@Sendable (UUID, ModelContext, Int?, String?) -> Void)?
    var completeBenchmarkReply = false
    // Only installed by the in-process synthetic receiver on its own gateway.
    // No environment switch, headers, credentials, or generated text.
    var inspectSubscriptionReply: (@Sendable (ModelContext, String?) -> Void)? = nil
    var inspectSubscriptionLookup: (@Sendable (UUID, String?) -> Void)? = nil
    #endif

    func invoke(_ policy: DispatchPolicy, localDraft: LocalReplyDraft? = nil,
                onText: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> CallResult {
        let snapshot = await store.snapshot()
        try policy.validate(snapshot)
        if policy.subagent != nil { try policy.checkSubagentBudget() }
        try policy.validateMaterial(snapshot)
        let plan = policy.plan
        let model = policy.model
        if !model.kind.isLocal {
            let text = try plan.input.reviewableText()
            if let reviewer = policy.claim.reviewModelID {
                guard let profile = snapshot.app.models.first(where: { $0.id == reviewer && $0.supportsLocalReview })
                else { throw StorageError("The configured local review model is unavailable.") }
                let input = LocalReview.context("Send approved material for \(plan.purpose) with \(model.kind.rawValue)", data: text)
                let review = try await perform(policy, model: profile, input: input, purpose: .review)
                try await account(review, owner: policy.claim.owner)
                try policy.validate(await store.snapshot())
                do { try LocalReview.validateDecision(review.output.text) } catch { throw ApprovalExpired(error) }
            }
        }
        return try await perform(policy, model: model, input: plan.input, purpose: plan.purpose,
                                 localDraft: localDraft, onText: onText)
    }

    private func perform(_ policy: DispatchPolicy, model: ModelProfile, input: ModelContext,
                         purpose: ContextPurpose, localDraft: LocalReplyDraft? = nil,
                         onText: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> CallResult {
        if purpose == .review { try CloudBoundary.validate(input, local: true) }
        let id = UUID()
        let guarded = client.checkingDispatch {
            // Runs after credential refresh, review, provider encoding, MLX loading and template fitting.
            try await policy.verifyLiveWorkspaceSources(host: host, store: store)
            try policy.validate(await store.snapshot())
            try await store.checkedUpdate(check: { state, tx in
                let delivery = state.context.requests[policy.claim.run.id]?.selection?.delivery
                guard (delivery != nil) == (policy.plan.inlineComparison != nil) else { throw ObsoleteAttempt() }
                if let inline = policy.plan.inlineComparison {
                    try inline.checkLedger(TaskLedger(tx), claim: policy.claim, in: state)
                    try Task.checkCancellation()
                }
                if let comparison = policy.comparison {
                    try comparison.checkLedger(TaskLedger(tx), claim: policy.claim, in: state)
                    try policy.checkDeadline()
                    try Task.checkCancellation()
                    return
                }
                guard let dispatch = policy.subagent else { return }
                // Cancellation and progress are journaled independently of
                // the snapshot. Fence both the local review and the handoff.
                let ledger = TaskLedger(tx)
                if let child = dispatch.id {
                    try ledger.requireRunningSubagent(policy.claim, id: child, round: dispatch.round,
                                                      source: policy.subagentSource, in: state)
                } else {
                    guard try ledger.summary(policy.claim.run.id)?.subagentAttempt == policy.claim.owner.attemptID
                    else { throw ObsoleteAttempt() }
                }
                try policy.checkDeadline()
                try Task.checkCancellation()
            }) { state in
                try policy.validate(state, verifyFiles: false)
                try policy.validateMaterial(state)
                try policy.checkServiceDestination(model, purpose: purpose, in: state)
                try policy.checkDeadline()
                let revision = state.app.revision
                if policy.plan.steering.sequence > 0 && purpose != .review {
                    try state.applySteering(policy.plan.steering, to: policy.claim.run.id)
                }
                try state.reserveCall(id, for: policy.claim, purpose: purpose, modelID: model.id,
                                      reviewing: purpose == .review ? policy.plan.purpose : nil,
                                      subagent: policy.subagent)
                state.context.calls[id]?.dispatchedAt = .now
                if policy.subagent == nil, policy.plan.sideQuestionID == nil, purpose == .reply || purpose == .lookup {
                    try state.confirmMainContinuation(policy.claim.run.id, since: revision)
                    try state.captureDocumentFrame(id: id, plan: policy.plan, input: input)
                }
            }
            #if DEBUG
            if purpose == .reply && model.kind == .chatGPT {
                inspectSubscriptionReply?(input, policy.plan.presentationOffer?.header)
            } else if purpose == .lookup && model.kind == .chatGPT {
                inspectSubscriptionLookup?(id, policy.plan.dependencies.document?.nonce)
            }
            #endif
        }
        let output: ModelOutput
        if model.kind == .mlx {
            let budget = try policy.generationBudget(for: purpose, in: await store.snapshot())
            output = try await localModels.withModel(model) { location in
                // A one-turn name draft is never a replaceable or partial reply.
                // Use the validated trace, not a label or wording in user text.
                let nameDraft = purpose == .reply && policy.plan.trace.preferredNameRevision != nil
                let needsFinal = purpose != .reply || policy.plan.sideQuestionID != nil || nameDraft || policy.agentToolStep != nil
                #if DEBUG
                let requireComplete = needsFinal || completeBenchmarkReply
                #else
                let requireComplete = needsFinal
                #endif
                // Document workers and their coordinator return strict JSON.
                // Keep sampling unchanged for the planner and the final reply.
                let structuredCheck = purpose == .lookup && policy.subagent != nil &&
                    (input.localDocumentCheck || policy.localDocumentCoordination)
                // A negotiated reply is either JSON or the single sentence for
                // a host-verified table. Both must fit the same reply budget.
                var request = ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                    context: input, maxOutputTokens: policy.outputLimit(for: purpose), localModel: location,
                    requiresCompleteOutput: requireComplete, greedyLocalDecoding: structuredCheck,
                    prefersDirectLocalResponse: purpose == .reply && policy.plan.prefersDirectLocalResponse)
                request.generationBudget = budget
                if purpose == .reply, let offer = policy.plan.presentationOffer {
                    request.localCanvasHeader = offer.creationHeader
                    request.presentationFallbackHeader = offer.header
                }
                if !requireComplete { request.localDraft = localDraft }
                request.recordsLocalFailureUsage = true
                do {
                    #if DEBUG
                    let frame = request
                    return try await Self.$currentCallID.withValue(id) {
                        Self.observeLocal?(id, frame.context, frame.maxOutputTokens, nil)
                        let value: ModelOutput
                        do {
                            if nameDraft { value = try await guarded.generate(frame) }
                            else { value = try await guarded.generateStreaming(frame, onText: onText) }
                        } catch {
                            if let usage = error as? StoppedLocalDraft {
                                Self.observeStop?(id, usage.reachedLimit ? "output-limit" : "invalid")
                            } else if let failure = error as? ModelExecutionError {
                                Self.observeStop?(id, failure == .outputLimit ? "output-limit" :
                                    (failure == .unexpectedResponse ? "invalid" : "other"))
                            } else {
                                Self.observeStop?(id, "other")
                            }
                            throw error
                        }
                        Self.observeLocal?(id, frame.context, frame.maxOutputTokens, value.text)
                        return value
                    }
                    #else
                    if nameDraft { return try await guarded.generate(request) }
                    return try await guarded.generateStreaming(request, onText: onText)
                    #endif
                } catch let usage as StoppedLocalDraft {
                    try await account(usage, id: id, owner: policy.claim.owner)
                    // Only a committed change to a replaceable draft may
                    // request a rewrite. Usage never authorizes a retry.
                    if let draft = request.localDraft, usage.reachedLimit || draft.isSuperseded {
                        try policy.validate(await store.snapshot(), verifyFiles: false)
                    }
                    throw usage.reachedLimit ? ModelExecutionError.outputLimit : .unexpectedResponse
                }
            }
        } else {
            let request = try await request(for: policy, input: input, purpose: purpose)
            let streaming = purpose == .reply && policy.agentToolStep == nil
            @Sendable func sendPrepared() async throws -> ModelOutput {
                var prepared = request
                prepared.recordRejectedUsage = { receipt in
                    try await self.account(CallResult(id: id, output: receipt), owner: policy.claim.owner)
                }
                if streaming { return try await guarded.generateStreaming(prepared, onText: onText) }
                return try await guarded.generate(prepared)
            }
            #if DEBUG
            if model.kind == .openAI, let observer = Self.observeAPI {
                // An in-process synthetic receiver sees only the public
                // context and completion. Keep the actual dispatch guard.
                output = try await Self.$currentCallID.withValue(id) {
                    observer(id, request.context, request.providerOutputLimit, nil)
                    let answer = try await sendPrepared()
                    observer(id, request.context, request.providerOutputLimit, answer.text)
                    return answer
                }
            } else {
                output = try await sendPrepared()
            }
            #else
            output = try await sendPrepared()
            #endif
        }
        return CallResult(id: id, output: output)
    }

    private func request(for policy: DispatchPolicy, input: ModelContext, purpose: ContextPurpose) async throws -> ModelRequest {
        let model = policy.model
        let current = await store.snapshot()
        try policy.validate(current, verifyFiles: false)
        if model.kind == .mock {
            return ModelRequest(provider: .stub, endpoint: URL(fileURLWithPath: "/"), model: model.model,
                                context: input, maxOutputTokens: policy.outputLimit(for: purpose), requiresCompleteOutput: purpose != .reply)
        }
        guard let connection = current.app.cloudConnection(for: model),
              connection.method.kind == model.kind else { throw ModelExecutionError.invalidConfiguration }
        let method = connection.method
        let endpoint = method == .chatGPTSubscription ? model.endpoint : method.endpoint
        guard let url = URL(string: endpoint) else { throw ModelExecutionError.invalidConfiguration }
        let key: String
        if method == .chatGPTSubscription {
            key = try await chatGPT.accessToken(for: connection.id)
        } else {
            key = try host.apiKey(for: current.keyFiles(for: connection).id(for: model))
        }
        try Task.checkCancellation()
        var request = ModelRequest(provider: method.executionProvider, endpoint: url, model: model.model, apiKey: key,
            context: input, maxOutputTokens: policy.outputLimit(for: purpose), cloudMethod: method,
            requiresCompleteOutput: purpose != .reply || policy.agentToolStep != nil || policy.browseCheck != nil || input.responseFunctions != nil)
        request.generationBudget = try policy.generationBudget(for: purpose, in: current)
        let teamLookup = purpose == .lookup && (policy.subagent != nil ||
            current.context.requests[policy.claim.run.id]?.permitsSubagents == true)
        // A planner or worker channel consumes decisions, not display text.
        // Never reinterpret a refusal or flatten mixed provider items into one.
        let deciding = purpose == .lookup && current.context.requests[policy.claim.run.id]?.permitsContinuedPlanning == true
        request.requiresSingleDecision = deciding && (model.kind == .chatGPT || model.kind == .openAI)
        request.rejectsProviderRefusal = request.requiresSingleDecision || policy.browseCheck != nil || ((policy.claim.isHomeResearch || policy.agentToolStep != nil) && purpose == .reply) ||
            (teamLookup && (model.kind == .chatGPT || model.kind == .openAI))
        #if DEBUG
        if policy.checkSyntheticWalk != nil { request.rejectsProviderRefusal = true }
        #endif
        request.requiresSingleToolMessage = model.kind == .chatGPT && (policy.browseCheck != nil || (policy.agentToolStep != nil && purpose == .reply))
        return request
    }

    func account(_ usage: StoppedLocalDraft, id: UUID, owner: AttemptToken) async throws {
        try await store.update { state in
            guard state.receiveUsage(id, for: owner, inputTokens: usage.inputTokens,
                                     outputTokens: usage.outputTokens, networkBytes: 0) else {
                throw ObsoleteAttempt()
            }
            state.revise()
        }
        try Task.checkCancellation()
    }

    func account(_ result: CallResult, owner: AttemptToken) async throws {
        try await store.update { state in
            if state.receive(result, for: owner) { state.revise() }
        }
    }
}

extension DispatchPolicy {
    /// Originals and system objects can change independently of SQLite. Reopen
    /// only the exact signed versions already used, without looking them up by
    /// name, adding new evidence or giving the model access to their content.
    func verifyLiveWorkspaceSources(host: Host, store: StateStore<ServerState>) async throws {
        let live = plan.dependencies.uses.compactMap { use -> WorkspaceSource? in
            guard case let .workspace(source) = use, source.kind == .file || source.kind == .external else { return nil }
            return source
        }
        guard !live.isEmpty else { return }
        let snapshot = await store.snapshot()
        try validate(snapshot, verifyFiles: false)
        guard let pin = snapshot.context.requests[claim.owner.taskID] else {
            throw ApprovalExpired(OperationGateway.Denied())
        }
        let gateway = OperationGateway(registry: registry)
        for source in live {
            try checkDeadline()
            try Task.checkCancellation()
            do {
                _ = try await gateway.readWorkspace(source, caller: .run(pin), in: snapshot, host: host, store: store)
            } catch is CancellationError { throw CancellationError() }
            catch {
                throw ApprovalExpired(StorageError("A workspace source is no longer available. Search again."))
            }
        }
    }
}
