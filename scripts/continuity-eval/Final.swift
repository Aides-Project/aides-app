// Replaces the independent entry so only one test can open the snapshot.
// INCLUDE MLX REPLAY

// This driver also replays older source snapshots. A concrete plan's
// preference takes precedence over this original presentation-only rule.
private protocol OriginalReplyPreference {
    var presentationOffer: PresentationOffer? { get }
}
extension ContextPlan: OriginalReplyPreference {}
private extension OriginalReplyPreference {
    var prefersDirectLocalResponse: Bool { presentationOffer != nil }
    func prefersDirectLocalResponse(for _: String) -> Bool { false }
}

struct OfflineFinalProbe {
    @Test func finalReplies() async throws {
        try await OfflineQAProbe().finalBatch()
    }
}

extension OfflineQAProbe {
    fileprivate func finalBatch() async throws {
        try await run("OfflineFinalProbe", evaluate: finalQuestion)
    }

    // Only inline text in this synthetic case. A name is a display label,
    // never a local path. The normal frozen request decides what to read.
    private func install(_ documents: [SyntheticDocument]?, in chat: ContinuityConversation) async throws -> [UUID] {
        guard let documents else { return [] }
        let registry = chat.registry
        let area = try #require(chat.fixture.chat.areaID)
        return try await chat.service.store.update { state in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let package = try #require(state.installed?.first { $0.value.manifest.id == "library" }?.key)
            let binding = ComponentBinding(area: area, component: package, kind: .connector, entry: "documents")
            try state.bind(binding)
            var copies = [LibraryDocument]()
            for document in documents {
                let data = Data(document.text.utf8)
                let copy = LibraryDocument(binding: binding.id, name: document.name,
                                           digest: LocalImport.digest(data), version: 1)
                let url = registry.file(copy.id)
                try LocalImport.makeDirectory(url.deletingLastPathComponent())
                try data.write(to: url, options: .withoutOverwriting)
                copies.append(copy)
            }
            state.documents = copies
            state.revise()
            return copies.map(\.id)
        }
    }

    private func finalQuestion(_ index: Int, batch: Batch, snapshot: MLXExperiment,
                               location: MLXModelLocation) async throws -> Observation {
        guard batch.system.isEmpty, let histories = batch.histories, histories.count == batch.questions.count
        else { throw ModelExecutionError.invalidConfiguration }
        let history = histories[index]
        let first = FirstText()
        var row = Observation(index: index, greedy: batch.greedy ?? false, stage: "fixture", seeded: 0, refits: 0)
        var fittedDocuments: [Int]?
        var captured: (plan: ContextPlan, start: FittedInput.Initial, model: ModelProfile, hostMS: Double)?
        var refitMS = 0.0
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
            row.stage = "documents"
            let documentIDs = try await install(history.documents, in: chat)
            row.stage = "submit"
            let claim = try await chat.submit(batch.questions[index], peer: history.peer)
            let state = await store.snapshot()
            row.stage = "assemble"
            let assembly = ContinuousClock.now
            var turn = try await snapshot.replyTurn(claim, state: state, chat: chat, model: model)
            let initial = DispatchPolicy(claim: claim, model: model, plan: try turn.plan(.reply, model: model),
                                         registry: chat.registry)
            try initial.validate(state)
            try initial.validateMaterial(state)
            let hostMS = milliseconds(assembly.duration(to: .now))
            row.assemblyMS = hostMS
            if batch.captureInput == true {
                let provenance = FittedInput.Initial(turn, policy: initial, state: state, transcript: state.app.chats[0].messages)
                captured = (initial.plan, provenance, model, hostMS)
            }

            row.stage = "generate"
            row.verifiedDocuments = documentIDs.indices.filter { initial.plan.verifiedIDs.contains(documentIDs[$0]) }
            let start = ContinuousClock.now
            defer { if row.ms == nil { row.ms = milliseconds(start.duration(to: .now)) } }
            var plan = initial.plan
            while true {
                let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: chat.registry)
                let limit = policy.outputLimit(for: .reply)
                let direct = batch.thinking == "off" || (batch.thinking == "production"
                    ? (plan.prefersDirectLocalResponse || plan.prefersDirectLocalResponse(for: location.modelID))
                    : plan.presentationOffer != nil)
                var request = ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                    context: plan.input, maxOutputTokens: min(limit, batch.maxOutput ?? limit), localModel: location,
                    greedyLocalDecoding: row.greedy, prefersDirectLocalResponse: direct)
                request.localCanvasHeader = plan.presentationOffer?.creationHeader
                if plan.presentationOffer == nil { request.localDraft = LocalReplyDraft() }
                row.inputBytes = try plan.input.inputBytes()
                row.maxOutput = request.maxOutputTokens
                row.direct = direct
                if !documentIDs.isEmpty {
                    let sent = Set(plan.trace.sources.filter { $0.kind == .reference }.map(\.location.id))
                    fittedDocuments = documentIDs.indices.filter { sent.contains(documentIDs[$0]) }
                }
                captured?.plan = plan
                do {
                    try await generate(request, model: location, first: first, start: start, row: &row) {
                        let live = await store.snapshot()
                        try policy.validate(live)
                        try policy.validateMaterial(live)
                        await first.fit()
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
                    refitMS = milliseconds(start.duration(to: .now))
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            row.error = error is MLXRuntimeError || error is ModelExecutionError
                ? String(describing: error) : String(describing: type(of: error))
        }
        row.fitted = await first.fitted
        if row.fitted == true, row.inputTokens != nil {
            row.sentDocuments = fittedDocuments
            if let captured {
                row.fittedInput = try FittedInput(captured.plan, from: captured.start, model: captured.model,
                    hostMS: captured.hostMS, refitMS: refitMS, requestedOutput: row.maxOutput, inputTokens: row.inputTokens)
            }
        }
        row.peakBytes = MLXRuntime.reviewBenchmarkPeakBytes
        return row
    }
}
