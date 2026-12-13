import AidesCore
import AidesExecution
import Foundation

actor JobRunner {
    private let host: Host
    private let store: StateStore<ServerState>
    private let chatGPT: ChatGPTConnection
    private let localModels: LocalModelLibrary
    private let client: ModelClient
    private var running: (id: UUID, handle: Task<Void, Never>)?
    private var titleTasks: [UUID: Task<Void, Never>] = [:]
    private var refinement: Task<Void, Never>?
    private var startedAt: ContinuousClock.Instant?
    private var activeTrace: ContextTrace?
    private var replyDraft: ReplyDraft?

    private enum GenerationPurpose {
        case reply, lookup, title

        var outputLimit: Int { self == .reply ? 2_048 : (self == .lookup ? 512 : 64) }

        func canDispatch(_ status: WorkStatus) -> Bool {
            switch self {
            case .reply, .lookup: status == .running
            case .title: [.completed, .failed, .waiting].contains(status)
            }
        }
    }

    private struct ReplyDraft: Sendable {
        let id: UUID
        let attemptID = UUID()
        let chatID: UUID
        let originMessageID: UUID
        var text = ""

        var preview: ReplyPreview? {
            guard !text.isEmpty else { return nil }
            return ReplyPreview(
                id: id, attemptID: attemptID, chatID: chatID, originMessageID: originMessageID, text: text
            )
        }

    }

    init(host: Host, store: StateStore<ServerState>, chatGPT: ChatGPTConnection, localModels: LocalModelLibrary,
         client: ModelClient = ModelClient()) {
        self.client = client
        self.host = host
        self.store = store
        self.chatGPT = chatGPT
        self.localModels = localModels
    }

    func start() async {
        defer {
            running?.handle.cancel()
            refinement?.cancel()
            for task in titleTasks.values { task.cancel() }
        }
        while !Task.isCancelled {
            do {
                if running == nil, let job = try await claim() {
                    refinement?.cancel()
                    running = (job.id, Task { await run(job) })
                }
                try await Task.sleep(for: .milliseconds(300))
            } catch is CancellationError {
                return
            } catch {
                // Do not print job payloads or provider errors into service logs.
                FileHandle.standardError.write(Data("Task queue could not update local state.\n".utf8))
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    func replyPreview(after attemptID: UUID?, byteCount: Int) async throws -> ReplyPreviewUpdate {
        let deadline = ContinuousClock.now + .seconds(12)
        while true {
            let current = replyDraft?.preview
            if current?.attemptID != attemptID || (current?.text.utf8.count ?? 0) != byteCount || .now >= deadline {
                return ReplyPreviewUpdate(preview: current)
            }
            try await Task.sleep(for: current == nil ? .milliseconds(160) : .milliseconds(65))
        }
    }

    func cancel(_ id: UUID) {
        if running?.id == id { running?.handle.cancel() }
    }

    private func claim() async throws -> WorkItem? {
        let snapshot = await store.snapshot()
        guard snapshot.app.tasks.contains(where: { snapshot.isReply($0) && $0.status == .queued }) else { return nil }
        return try await store.update { state in
            guard let index = state.app.tasks.firstIndex(where: { state.isReply($0) && $0.status == .queued }) else { return nil }
            state.context.requests[state.app.tasks[index].id]?.attemptID = UUID()
            state.app.tasks[index].status = .running
            state.app.tasks[index].updatedAt = .now
            state.app.tasks[index].error = nil
            state.revise()
            return state.app.tasks[index]
        }
    }

    private func run(_ work: WorkItem) async {
        let snapshot = await store.snapshot()
        startedAt = .now
        let pinnedModel = snapshot.app.models.first(where: { $0.id == work.modelID })
        defer {
            activeTrace = nil
            replyDraft = nil
            running = nil
            if !Task.isCancelled, let pinnedModel {
                scheduleTitle(for: work, model: pinnedModel, snapshot: snapshot)
            }
        }
        do {
            guard let model = pinnedModel, snapshot.app.canUse(model, interactively: true) else {
                throw StorageError("The pinned model is unavailable.")
            }
            let output = try await generate(work, model: model, snapshot: snapshot)
            try Task.checkCancellation()
            try await finish(work, status: .completed, output: output)
            if snapshot.refinementModelID != nil {
                refinement = Task(priority: .utility) { [weak self] in
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { await self?.refine(work.id) }
                }
            }
        } catch is CancellationError {
            // The submitting service records cancellation. A shutdown is reconciled on restart.
        } catch let error as ModelExecutionError {
            let status: WorkStatus = [.rateLimited, .unavailable, .unauthorized].contains(error) ? .waiting : .failed
            try? await finish(work, status: status, error: error.errorDescription)
        } catch MLXRuntimeError.contextExceeded {
            try? await finish(work, status: .failed, error: MLXRuntimeError.contextExceeded.errorDescription)
        } catch {
            try? await finish(work, status: .waiting, error: (error as? StorageError)?.errorDescription ??
                              (error as? MLXRuntimeError)?.errorDescription ?? "The task could not complete.")
        }
    }

    private func refine(_ id: UUID) async {
        let snapshot = await store.snapshot()
        guard running == nil, titleTasks.isEmpty, !Task.isCancelled,
              let pass = LocalRefinement(id, state: snapshot) else { return }
        let client = self.client
        do {
            let output = try await localModels.withModel(pass.profile) { location in
                try await client.generate(ModelRequest(provider: .mlx, endpoint: location.directory, model: location.modelID,
                    context: pass.input, maxOutputTokens: 300, localModel: location, requiresCompleteOutput: true))
            }
            try await store.update { state in
                Self.record(output, in: &state)
                if !Task.isCancelled { pass.apply(output.text, to: &state) }
                state.revise()
            }
        } catch {
            // A failed idle pass leaves the original source quotation available.
        }
    }

    private func scheduleTitle(for work: WorkItem, model: ModelProfile, snapshot: ServerState) {
        guard let chatID = work.chatID, let origin = snapshot.replyMessages[work.id],
              snapshot.app.chats.contains(where: {
                  $0.id == chatID && $0.awaitsAutomaticTitle == true &&
                      $0.messages.first(where: { $0.role == .user })?.id == origin
              }) else { return }
        // Let the first reply use local inference and provider capacity first.
        titleTasks[work.id] = Task(priority: .utility) {
            await generateTitle(for: work, model: model, chatID: chatID, origin: origin)
        }
    }

    private func generate(
        _ work: WorkItem, model: ModelProfile, snapshot: ServerState
    ) async throws -> ModelOutput {
        var context = try ChatContextPreparation.prepare(
            work: work, model: model, snapshot: snapshot, attachmentState: await store.snapshot()
        )
        var final = ContextPlan(purpose: .reply, input: context, trace: ContextTrace())
        if let pinned = snapshot.context.requests[work.id] {
            guard pinned.scope.revision == snapshot.contextRevision else { throw StorageError("Context changed.") }
            var session = try TurnSession(pinned, state: snapshot, work: work, model: model,
                                          registry: ComponentRegistry(workspace: host.directory), base: context)
            var tokens = 0
            var attempts = 0
            while session.needsLookup {
                try Task.checkCancellation()
                let plan = try session.plan(.lookup, model: model)
                let (request, active) = try await prepareRequest(
                    for: work, model: model, snapshot: snapshot, context: plan.input, purpose: .lookup, dependencies: plan.dependencies
                )
                attempts += 1
                do {
                    let output = try await lookup(request, model: active)
                    try Task.checkCancellation()
                    tokens += output.inputTokens ?? 0
                    try await store.update { state in
                        Self.record(output, in: &state)
                        state.revise()
                    }
                    let latest = await store.snapshot()
                    try latest.validateRequest(work, model: model)
                    try plan.dependencies.validate(pinned, state: latest, registry: session.catalog.registry)
                    if try !session.consume(output.text, state: latest) { break }
                } catch LookupFailure.invalidResponse {
                    let latest = await store.snapshot()
                    try latest.validateRequest(work, model: model)
                    try plan.dependencies.validate(pinned, state: latest, registry: session.catalog.registry)
                    try session.fallback(state: latest)
                    break
                }
            }
            let plan = try session.plan(.reply, model: model)
            final = plan
            context = plan.input
            activeTrace = plan.trace
            activeTrace?.calls = attempts + 1
            activeTrace?.inputTokens = tokens
        }
        while true {
            do {
                if let trace = activeTrace {
                    final.trace = trace
                    try final.refit(context)
                    activeTrace = final.trace
                }
                return try await deliver(work, model: model, snapshot: snapshot, plan: final)
            } catch MLXRuntimeError.contextExceeded {
                guard let smaller = context.discardingOldestOptionalContent() else { throw MLXRuntimeError.contextExceeded }
                context = smaller
            }
        }
    }

    private func lookup(_ request: ModelRequest, model: ModelProfile) async throws -> ModelOutput {
        let client = self.client
        let models = localModels
        return try await withThrowingTaskGroup(of: ModelOutput.self) { group in
            group.addTask {
                if request.provider == .mlx {
                    return try await models.withModel(model) { location in
                        try await client.generate(request.usingLocalModel(location))
                    }
                }
                return try await client.generate(request)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
                throw ModelExecutionError.unavailable
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private func deliver(_ work: WorkItem, model: ModelProfile, snapshot: ServerState, plan: ContextPlan) async throws -> ModelOutput {
        let (request, activeModel) = try await prepareRequest(
            for: work, model: model, snapshot: snapshot, context: plan.input, purpose: .reply, dependencies: plan.dependencies
        )
        guard let chatID = work.chatID, let origin = snapshot.replyMessages[work.id] else {
            throw StorageError("The original chat message is unavailable.")
        }
        replyDraft = ReplyDraft(id: work.id, chatID: chatID, originMessageID: origin)
        if request.provider == .mlx {
            let client = self.client
            return try await localModels.withModel(activeModel) { [weak self] location in
                try await client.generateStreaming(request.usingLocalModel(location)) { [weak self] delta in
                    await self?.appendReplyDelta(delta, id: work.id)
                }
            }
        }
        return try await client.generateStreaming(request) { [weak self] delta in
            await self?.appendReplyDelta(delta, id: work.id)
        }
    }

    private func prepareRequest(
        for work: WorkItem, model: ModelProfile, snapshot: ServerState, context: ModelContext,
        purpose: GenerationPurpose, dependencies: PlanDependencies = .init()
    ) async throws -> (ModelRequest, ModelProfile) {
        let dispatchState: ServerState
        if model.kind.isLocal {
            dispatchState = await store.snapshot()
        } else {
            let reviewedText = try context.reviewableText()
            try CloudBoundary.validate(reviewedText)
            let action = purpose == .title ? "Generate a chat title from the approved message" : "Send approved material for \(purpose)"
            try await LocalReview.check("\(action) with \(model.kind.rawValue)", data: reviewedText,
                                        in: snapshot, library: localModels)
            try Task.checkCancellation()
            dispatchState = await store.snapshot()
            try Self.checkCloudDispatch(work, purpose: purpose, reviewedState: snapshot, current: dispatchState)
        }
        guard let activeModel = dispatchState.app.models.first(where: { $0.id == model.id }),
              dispatchState.app.canUse(activeModel, interactively: true) else {
            throw StorageError("The pinned model is unavailable.")
        }
        let provider: ModelProvider = switch activeModel.kind {
        case .mock: .stub
        case .mlx: .mlx
        case .openAI: .openAI
        case .chatGPT: .chatGPT
        case .claude: .anthropic
        case .xAI: .xAI
        case .gemini: .gemini
        case .deepSeek: .deepSeek
        case .qwen: .qwen
        case .miniMax: .miniMax
        case .ollama, .codex, .claudeCode: throw ModelExecutionError.invalidConfiguration
        }
        let connection = dispatchState.app.cloudConnection(for: activeModel)
        let reviewedConnection = snapshot.app.cloudConnection(for: model)
        guard reviewedConnection?.credentialRevision == connection?.credentialRevision,
              work.cloudCredentialRevision == connection?.credentialRevision else {
            throw StorageError("The provider credential changed. Send a new message to use the updated connection.")
        }
        let endpointString = connection?.method == .chatGPTSubscription ? activeModel.endpoint
            : connection?.method.endpoint ?? activeModel.endpoint
        let endpoint = URL(string: endpointString) ?? URL(fileURLWithPath: "/")
        let key: String?
        if activeModel.kind == .chatGPT {
            guard let connection else { throw ModelExecutionError.unauthorized }
            key = try await chatGPT.accessToken(for: connection.id)
            try Task.checkCancellation()
            let current = await store.snapshot()
            try Self.checkCloudDispatch(work, purpose: purpose, reviewedState: snapshot, current: current)
            guard current.app.models.contains(where: { $0.id == activeModel.id }),
                  current.app.canUse(activeModel, interactively: true),
                  current.app.cloudConnection(for: activeModel)?.credentialRevision == connection.credentialRevision else {
                throw StorageError("The pinned model is unavailable.")
            }
        } else if activeModel.kind.needsAPIKey {
            guard let connection else { throw ModelExecutionError.unauthorized }
            key = try host.apiKey(for: dispatchState.cloudCredentialIDs?[connection.id] ?? activeModel.id)
        } else {
            key = nil
        }

        try Task.checkCancellation()
        let latest = await store.snapshot()
        try latest.validateRequest(work, model: activeModel)
        if purpose != .title, let pinned = latest.context.requests[work.id] {
            guard pinned.scope.revision == latest.contextRevision else { throw StorageError("Context changed.") }
            try dependencies.validate(pinned, state: latest, registry: ComponentRegistry(workspace: host.directory))
        }
        guard latest.context.requests[work.id]?.attemptID == snapshot.context.requests[work.id]?.attemptID,
              latest.app.tasks.contains(where: { $0.id == work.id && purpose.canDispatch($0.status) }),
              latest.app.models.contains(where: { $0.id == model.id && $0.kind == model.kind &&
                  $0.model == model.model && $0.endpoint == model.endpoint && $0.connectionID == model.connectionID &&
                  $0.contextLength == model.contextLength && latest.app.canUse($0, interactively: true) }) else {
            throw StorageError("The task or model changed before dispatch.")
        }
        if !model.kind.isLocal {
            try Self.checkCloudDispatch(work, purpose: purpose, reviewedState: snapshot, current: latest)
        }
        let request = ModelRequest(
            provider: provider, endpoint: endpoint, model: activeModel.model, apiKey: key,
            context: context, maxOutputTokens: purpose.outputLimit, cloudMethod: connection?.method,
            requiresCompleteOutput: purpose != .reply
        )
        if purpose == .lookup {
            try await store.update { state in
                guard var pin = state.context.requests[work.id],
                      pin.attemptID == snapshot.context.requests[work.id]?.attemptID,
                      model.kind.isLocal || pin.selection?.lookup == true, (pin.lookupCount ?? 0) < 3 else {
                    throw StorageError("Lookup authorization expired.")
                }
                pin.lookupCount = (pin.lookupCount ?? 0) + 1
                state.context.requests[work.id] = pin
            }
        }
        return (request, activeModel)
    }

    private func generateTitle(for work: WorkItem, model: ModelProfile, chatID: UUID, origin: UUID) async {
        defer { titleTasks[work.id] = nil }
        do {
            let snapshot = await store.snapshot()
            guard snapshot.app.tasks.contains(where: { $0.id == work.id && GenerationPurpose.title.canDispatch($0.status) }),
                  let chat = snapshot.app.chats.first(where: {
                      $0.id == chatID && $0.archivedAt == nil && $0.awaitsAutomaticTitle == true
                  }),
                  let first = chat.messages.first(where: { $0.role == .user }), first.id == origin else { return }
            let context = ChatTitleGeneration.context(for: first)
            let (request, activeModel) = try await prepareRequest(
                for: work, model: model, snapshot: snapshot, context: context, purpose: .title
            )
            let client = self.client
            let output: ModelOutput
            if request.provider == .mlx {
                output = try await localModels.withModel(activeModel) { location in
                    try await client.generate(request.usingLocalModel(location))
                }
            } else {
                output = try await client.generate(request)
            }
            try Task.checkCancellation()
            let title = ChatTitleGeneration.title(from: output.text)
            try await store.update { state in
                Self.record(output, in: &state)
                if let title, let index = state.app.chats.firstIndex(where: { $0.id == chatID }) {
                    state.app.chats[index].applyAutomaticTitle(title, firstMessageID: origin)
                }
                state.revise()
            }
        } catch {
            // The original title is a fallback. Title failures do not affect the reply.
        }
    }

    private static func checkCloudDispatch(
        _ work: WorkItem, purpose: GenerationPurpose, reviewedState: ServerState, current: ServerState
    ) throws {
        guard current.app.settings.reviewModelID == reviewedState.app.settings.reviewModelID,
              current.app.tasks.contains(where: {
                  $0.id == work.id && $0.approvedCloud && purpose.canDispatch($0.status) &&
                      $0.cloudPreferenceRevision == work.cloudPreferenceRevision
              }),
              purpose == .title || work.cloudPreferenceRevision == nil ||
                  current.app.settings.preferenceRevision == work.cloudPreferenceRevision,
              purpose != .title || current.app.chats.contains(where: {
                  $0.id == work.chatID && $0.archivedAt == nil && $0.awaitsAutomaticTitle == true
              }) else {
            throw StorageError("The approval or review policy changed before dispatch.")
        }
    }

    private func appendReplyDelta(_ delta: String, id: UUID) {
        guard !Task.isCancelled, replyDraft?.id == id else { return }
        if let startedAt, activeTrace?.firstTextMilliseconds == nil && !delta.isEmpty {
            let duration = startedAt.duration(to: .now).components
            activeTrace?.firstTextMilliseconds = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
        }
        replyDraft?.text += delta
    }

    private static func record(_ output: ModelOutput, in state: inout ServerState) {
        state.app.metrics.requests += 1
        state.app.metrics.inputTokens += output.inputTokens ?? 0
        state.app.metrics.outputTokens += output.outputTokens ?? 0
        state.app.metrics.networkBytes += output.networkBytes
    }

    private func finish(
        _ work: WorkItem, status: WorkStatus, output: ModelOutput? = nil, error: String? = nil
    ) async throws {
        if let startedAt, activeTrace?.firstTextMilliseconds == nil, output != nil {
            let duration = startedAt.duration(to: .now).components
            activeTrace?.firstTextMilliseconds = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
        }
        let preparedTrace = activeTrace
        try await store.update { state in
            guard let index = state.app.tasks.firstIndex(where: { $0.id == work.id && $0.status == .running }) else { return }
            state.app.tasks[index].status = status
            state.app.tasks[index].updatedAt = .now
            state.app.tasks[index].result = output?.text
            state.app.tasks[index].error = error
            if let output {
                Self.record(output, in: &state)
                if let chat = state.app.chats.firstIndex(where: { $0.id == work.chatID }),
                   let origin = state.replyMessages[work.id],
                   let message = state.app.chats[chat].messages.firstIndex(where: { $0.id == origin }) {
                    state.app.chats[chat].messages.insert(
                        Message(output.text, role: .assistant, id: work.id), at: message + 1
                    )
                }
            }
            if status == .completed {
                var trace = preparedTrace ?? ContextTrace()
                trace.inputTokens += output?.inputTokens ?? 0
                trace.completedAtRevision = state.app.revision + 1
                trace.restricted = trace.restricted || state.pendingChatAttachments?[work.id] != nil
                state.context.traces[work.id] = trace
                state.indexCompletedTurn(work)
                state.maintainMemory(work)
            }
            if status.isTerminal { state.discardChatAttachments(for: work.id) }
            state.revise()
        }
    }
}
