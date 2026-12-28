// Shared by offline MLX planning and final answers. No model call during seeding.
extension MLXExperiment {
    func gateway(_ f: OperationFixture) async throws -> (ModelProfile, ModelGateway) {
        let store = f.service.store
        let variant = artifact.variant
        let profile = ModelProfile(id: f.model.id, name: artifact.modelName, kind: .mlx, endpoint: "",
            model: variant.id, supportsVision: variant.acceptsImages, contextLength: window)
        try await store.update { state in
            state.app.models = [profile]
            state.revise()
        }
        let local = LocalModelLibrary(directory: catalog, store: store, artifacts: [variant.id: artifact],
            transfer: { _, _, _, _ in throw StorageError("The MLX probe is offline.") })
        try await local.restoreProfiles()
        let state = await store.snapshot()
        let model = try #require(state.app.models.first { $0.id == profile.id && $0.canRun })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: local, client: ModelClient())
        return (model, gateway)
    }

    func replyTurn(_ claim: ClaimedReply, state: ServerState, chat: ContinuityConversation,
                   model: ModelProfile) async throws -> TurnSession {
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        return try await TurnSession(pin, latest: { state }, work: claim.run, model: model,
                                     registry: chat.registry, base: base)
    }

    func replyPolicy(_ claim: ClaimedReply, state: ServerState, chat: ContinuityConversation,
                     model: ModelProfile) async throws -> DispatchPolicy {
        var turn = try await replyTurn(claim, state: state, chat: chat, model: model)
        let plan = try turn.plan(.reply, model: model)
        return DispatchPolicy(claim: claim, model: model, plan: plan, registry: chat.registry)
    }

    // Replay only the input corpus. Seed turns need the exact same frozen
    // target and window as the question. They never invoke the local model.
    func seed(_ pair: [String], file: ChatFileAttachment?, chat: ContinuityConversation,
              model: ModelProfile) async throws {
        let claim = try await chat.submit(pair[0], file: file)
        let store = chat.service.store
        let state = await store.snapshot()
        let policy = try await replyPolicy(claim, state: state, chat: chat, model: model)
        let result = CallResult(id: UUID(), output: .init(text: pair[1], inputTokens: nil, outputTokens: nil))
        try await store.update { live in
            try policy.validate(live)
            try policy.validateMaterial(live)
            try live.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
            live.context.calls[result.id]?.dispatchedAt = .now
            try live.completeReply(claim, model: model, result: result, trace: policy.plan.trace)
        }
    }
}
