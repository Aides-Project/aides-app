// Replaces the independent entry so only one test can open the snapshot.
// INCLUDE MLX REPLAY

struct OfflineFinalProbe {
    @Test func finalReplies() async throws {
        try await OfflineQAProbe().finalBatch()
    }
}

extension OfflineQAProbe {
    fileprivate func finalBatch() async throws {
        try await run("OfflineFinalProbe", evaluate: finalQuestion)
    }

    private func finalQuestion(_ index: Int, batch: Batch, snapshot: MLXExperiment,
                               location: MLXModelLocation) async throws -> Observation {
        guard batch.system.isEmpty, let histories = batch.histories, histories.count == batch.questions.count
        else { throw ModelExecutionError.invalidConfiguration }
        let history = histories[index]
        let first = FirstText()
        var row = Observation(index: index, greedy: batch.greedy ?? false, stage: "fixture", seeded: 0, refits: 0)
        do {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let chat = ContinuityConversation(fixture: f)
            let store = f.service.store
            let (model, _) = try await snapshot.gateway(f)
            guard model.model == location.modelID, model.contextLength == location.contextLength
            else { throw MLXRuntimeError.missingModel }
            row.stage = "seed"
            for (i, pair) in history.turns.enumerated() {
                try Task.checkCancellation()
                let file = pair.count == 3 ? ChatFileAttachment(name: "note.txt", text: pair[2]) : nil
                try await snapshot.seed(pair, file: file, chat: chat, model: model)
                row.seeded = i + 1
            }
            row.stage = "submit"
            let claim = try await chat.submit(batch.questions[index], peer: history.peer)
            let state = await store.snapshot()
            row.stage = "assemble"
            let assembly = ContinuousClock.now
            let initial = try await snapshot.replyPolicy(claim, state: state, chat: chat, model: model)
            try initial.validate(state)
            try initial.validateMaterial(state)
            row.assemblyMS = milliseconds(assembly.duration(to: .now))

            row.stage = "generate"
            let start = ContinuousClock.now
            defer { if row.ms == nil { row.ms = milliseconds(start.duration(to: .now)) } }
            var plan = initial.plan
            while true {
                let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: chat.registry)
                let limit = policy.outputLimit(for: .reply)
                let direct = batch.thinking == "off" || plan.presentationOffer != nil
                var request = ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                    context: plan.input, maxOutputTokens: min(limit, batch.maxOutput ?? limit), localModel: location,
                    greedyLocalDecoding: row.greedy, prefersDirectLocalResponse: direct)
                request.localCanvasHeader = plan.presentationOffer?.creationHeader
                request.localDraft = LocalReplyDraft()
                row.inputBytes = try plan.input.inputBytes()
                row.maxOutput = request.maxOutputTokens
                row.direct = direct
                do {
                    try await generate(request, model: location, first: first, start: start, row: &row) {
                        await first.fit()
                        let live = await store.snapshot()
                        try policy.validate(live)
                        try policy.validateMaterial(live)
                    }
                    if let n = row.inputTokens, let m = row.outputTokens {
                        row.atLimit = m >= min(location.contextLength - n, request.maxOutputTokens)
                    }
                    if row.error == nil { row.stage = "complete" }
                    break
                } catch let usage as StoppedLocalDraft where usage.reachedLimit {
                    row.inputTokens = usage.inputTokens
                    row.outputTokens = usage.outputTokens
                    row.atLimit = true
                    throw ModelExecutionError.outputLimit
                } catch MLXRuntimeError.contextExceeded {
                    guard !(await first.fitted), try plan.trimOptional() else { throw MLXRuntimeError.contextExceeded }
                    row.refits? += 1
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            row.error = error is MLXRuntimeError || error is ModelExecutionError
                ? String(describing: error) : String(describing: type(of: error))
        }
        row.fitted = await first.fitted
        row.peakBytes = MLXRuntime.reviewBenchmarkPeakBytes
        return row
    }
}
