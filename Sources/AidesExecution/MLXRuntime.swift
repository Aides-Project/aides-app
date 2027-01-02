import enum AidesCore.HomeInferencePurpose
import Foundation
#if DEBUG
import CryptoKit
#endif

#if canImport(MLX)
import CoreImage
import Metal
import MLX
import MLXLLM
import MLXLMCommon
import MLXVLM
import Synchronization
import Tokenizers
#endif

/// The server supplies a verified, local snapshot. The runtime never resolves or downloads a repository.
public struct MLXModelLocation: Sendable {
    public let modelID: String
    public let directory: URL
    public let supportsImages: Bool
    public let weightBytes: Int64
    public let contextLength: Int
    public let keepLoaded: Bool

    public init(modelID: String, directory: URL, supportsImages: Bool, weightBytes: Int64,
                contextLength: Int, keepLoaded: Bool) {
        self.modelID = modelID
        self.directory = directory
        self.supportsImages = supportsImages
        self.weightBytes = weightBytes
        self.contextLength = contextLength
        self.keepLoaded = keepLoaded
    }
}

public enum MLXRuntimeError: LocalizedError, Sendable {
    case unavailable
    case noMetalDevice
    case missingMetalLibrary
    case missingModel
    case unsupportedModel
    case insufficientMemory
    case contextExceeded
    case queueFull
    case modelInUse

    public var errorDescription: String? {
        switch self {
        case .unavailable: "MLX inference is unavailable in this App Server build."
        case .noMetalDevice: "This Mac does not expose a Metal GPU to App Server."
        case .missingMetalLibrary: "The MLX Metal library is missing or unreadable. Reinstall Aides."
        case .missingModel: "The verified MLX model could not be opened. Download it again."
        case .unsupportedModel: "This MLX model’s architecture is unsupported by the bundled runtime."
        case .insufficientMemory: "The model and its context exceed the available MLX memory budget."
        case .contextExceeded: "The current message and required context exceed this model’s context window. Shorten the message or increase the window in Settings → Models."
        case .queueFull: "The local inference queue is full. Try again later."
        case .modelInUse: "This MLX model is running or queued. Try again when it is idle."
        }
    }
}

public actor MLXRuntime {
    public static let shared = MLXRuntime()

    #if DEBUG
    /// Offline fixture attestation only. No transient or generated text leaves the runtime here.
    @TaskLocal package static var reviewAnswerBoundary: (@Sendable (Bool) -> Void)?
    /// Synthetic inputs only. A single fingerprint covers the rendered
    /// prompt, including any prefill. Never report individual token IDs.
    @TaskLocal package static var observePrefill: (@Sendable (Bool, Bool, Float, Int, Int, String) -> Void)?

    nonisolated static func prefillDigest(_ ids: [Int]) -> String {
        let words = ids.map { Int64($0).littleEndian }
        return words.withUnsafeBytes { bytes in
            SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
        }
    }
    #endif

    public init() {}

    #if canImport(MLX)
    private enum Residency {
        case fromRequest
        case configured(String?)
    }

    private struct Loaded {
        let directory: URL
        let container: ModelContainer
        let weightBytes: Int64
        var lastUse: ContinuousClock.Instant
        var keepLoaded: Bool
    }

    private struct Waiter {
        let id: UUID
        let modelID: String
        let question: Bool
        let continuation: CheckedContinuation<Void, any Error>
    }

    private static let gib: Int64 = 1_073_741_824
    private static let idleTime: Duration = .seconds(120)
    private var loaded: [String: Loaded] = [:]
    private var idleTasks: [String: Task<Void, Never>] = [:]
    private var activeModel: String?
    private var homeWork: (purpose: HomeInferencePurpose, task: Task<ModelOutput, Error>)?
    private var queue: [Waiter] = []
    private var residency = Residency.fromRequest
    private var discardAfterUse = Set<String>()
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var memoryBudget: Int64?
    #endif

    #if DEBUG
    public nonisolated static var reviewBenchmarkPeakBytes: Int {
        #if canImport(MLX)
        Memory.peakMemory
        #else
        0
        #endif
    }
    #endif

    public nonisolated static func verifyMetal() throws {
        #if canImport(MLX)
        _ = try metalDevice()
        let sum = Device.withDefaultDevice(.gpu) {
            MLXArray([1, 2, 3]).sum().item(Int.self)
        }
        guard sum == 6 else { throw MLXRuntimeError.missingMetalLibrary }
        #else
        throw MLXRuntimeError.unavailable
        #endif
    }

    public func hasLoaded(modelID: String) -> Bool {
        #if canImport(MLX)
        loaded[modelID] != nil
        #else
        false
        #endif
    }

    public func retainOnlyResidentModel(modelID: String?) {
        #if canImport(MLX)
        if case .configured(let old?) = residency, old != modelID {
            releaseResident(old)
        }
        residency = .configured(modelID)
        if let modelID {
            discardAfterUse.remove(modelID)
            monitorPressure()
        }
        for id in Array(loaded.keys) {
            if loaded[id]?.keepLoaded == true && id != modelID { releaseResident(id) }
            loaded[id]?.keepLoaded = id == modelID
            scheduleIdleUnload(id)
        }
        #endif
    }

    public func unload(modelID: String) throws {
        #if canImport(MLX)
        guard activeModel != modelID, !queue.contains(where: { $0.modelID == modelID }) else {
            throw MLXRuntimeError.modelInUse
        }
        discard(modelID)
        #endif
    }

    public func warm(_ location: MLXModelLocation) async throws {
        #if canImport(MLX)
        guard shouldKeep(location) else { return }
        try await acquire(location.modelID)
        defer { finish(location.modelID) }
        try Task.checkCancellation()
        guard shouldKeep(location) else { return }
        _ = try await container(for: location)
        #else
        throw MLXRuntimeError.unavailable
        #endif
    }

    public func checkMemory(for location: MLXModelLocation) throws {
        #if canImport(MLX)
        _ = try availableForOtherModels(whileUsing: location)
        #else
        throw MLXRuntimeError.unavailable
        #endif
    }

    // Only set this template option when the host negotiated a bounded
    // answer. An ordinary chat keeps the installed template's own defaults.
    nonisolated static func templateOptions(for request: ModelRequest) -> [String: any Sendable]? {
        request.requiresCompleteOutput || request.prefersDirectLocalResponse ? ["enable_thinking": false] : nil
    }

    /// Keep the group's total preprocessing cost within the smallest
    /// bundled Qwen vision budget (1,280 merged patches of 28 × 28 pixels).
    /// A single image retains the processor's native defaults.
    nonisolated static func imagePixelLimit(for count: Int) -> Int? {
        count > 1 ? 1_280 * 28 * 28 / count : nil
    }

    public func generate(
        _ request: ModelRequest, local: MLXModelLocation,
        beforeInference: @escaping @Sendable () async throws -> Void = {},
        onText: @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput {
        #if canImport(MLX)
        guard local.supportsImages || request.context.images.isEmpty else {
            throw ModelExecutionError.invalidConfiguration
        }
        #if DEBUG
        MLXCompetitionEvent.report?(.queued(local.contextLength))
        #endif
        return try await withInferenceSlot(local.modelID, purpose: request.homePurpose) {
            try await self.generateAcquired(request, local: local, beforeInference: beforeInference, onText: onText)
        }
        #else
        throw MLXRuntimeError.unavailable
        #endif
    }

    #if canImport(MLX)
    #if DEBUG
    var pendingInferenceCount: Int { queue.count }
    #endif

    /// Home questions can wait for ordinary work, but never hold up a new
    /// review for the duration of a long answer. Drain the cancelled worker
    /// before releasing its slot so two models cannot race on the GPU.
    func withInferenceSlot(_ id: String, purpose: HomeInferencePurpose?,
                           perform: @escaping @Sendable () async throws -> ModelOutput) async throws -> ModelOutput {
        try await acquire(id, purpose: purpose)
        defer { finish(id) }
        try Task.checkCancellation()
        #if DEBUG
        MLXCompetitionEvent.report?(.acquired)
        #endif
        guard let purpose else { return try await perform() }
        // A review can enqueue between a continuation being resumed and
        // this actor regaining control, before a worker exists to cancel.
        guard !queue.contains(where: { !$0.question }) else { throw MLXRuntimeError.modelInUse }
        monitorPressure()
        let worker = Task(priority: purpose == .observation ? .background : .userInitiated) {
            try Task.checkCancellation()
            let result = try await perform()
            try Task.checkCancellation()
            return result
        }
        homeWork = (purpose, worker)
        defer { homeWork = nil }
        return try await withTaskCancellationHandler {
            let outcome = await worker.result
            try Task.checkCancellation()
            if purpose == .conversation && worker.isCancelled { throw MLXRuntimeError.modelInUse }
            return try outcome.get()
        } onCancel: {
            worker.cancel()
        }
    }

    nonisolated static func loadWhileIdle<Value: Sendable>(
        _ load: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let stopped = Mutex(false)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await InterruptibleWeightLoading.$check.withValue({
                if stopped.withLock({ $0 }) { throw CancellationError() }
            }) {
                try await load()
            }
        } onCancel: {
            stopped.withLock { $0 = true }
        }
    }

    private func generateAcquired(
        _ request: ModelRequest, local: MLXModelLocation,
        beforeInference: @escaping @Sendable () async throws -> Void,
        onText: @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput {
        try Task.checkCancellation()
        let model: ModelContainer
        if request.homePurpose != nil {
            // A Home question can wait for an idle slot. It must not evict
            // the resident reviewer or the user's ordinary model to fit.
            model = try await Self.loadWhileIdle {
                try await self.container(for: local, mayEvict: false)
            }
        } else {
            model = try await container(for: local)
        }
        return try await model.perform { context in
            try Task.checkCancellation()
            let messages = try Self.chatMessages(for: request.context)
            let imageCount = request.context.images.count
            let template = try await context.processor.prepare(
                input: UserInput(chat: messages, processing: .init(maxPixels: Self.imagePixelLimit(for: imageCount)),
                                 additionalContext: Self.templateOptions(for: request))
            )
            // Every supported multi-image processor returns one grid per
            // image. A legacy processor must never silently take just one.
            if imageCount > 1, template.image?.frames?.count != imageCount {
                throw MLXRuntimeError.unsupportedModel
            }
            try Task.checkCancellation()
            let header = request.localCanvasHeader
            let input = try Self.prefill(template, header: header, tokenizer: context.tokenizer)
            // Count the rendered template, native images and assistant prefill before reserving a delivery.
            let promptTokens = input.text.tokens.size
            let outputLimit = try Self.generationLimit(promptTokens: promptTokens, contextLength: local.contextLength,
                                                       requested: request.maxOutputTokens, budget: request.generationBudget)
            var parameters = GenerateParameters(maxTokens: outputLimit, prefill: .init(stepSize: 512))
            if request.greedyLocalDecoding { parameters.temperature = 0 }
            let promptPrimesReasoning = context.configuration.reasoningConfig.map { reasoning in
                ReasoningEventEmitter.promptEndsInsideReasoning(
                    promptTokens: input.text.tokens.flattened().asArray(Int.self),
                    config: reasoning, tokenizer: context.tokenizer
                )
            } ?? false
            // Only a dedicated special token used by this template's open
            // assistant header may end generation. Never scan decoded prose.
            var configuration = context.configuration
            let tokenizer = context.tokenizer
            if let id = tokenizer.convertTokenToId(Self.roleMarker),
               !configuration.eosTokenIds.contains(id), tokenizer.convertIdToToken(id) == Self.roleMarker {
                let header = tokenizer.encode(text:Self.roleMarker + "assistant\n",addSpecialTokens:false)
                let count = template.text.tokens.size
                if (2...16).contains(header.count), count >= header.count,
                   Self.isRoleBoundary(id, raw:tokenizer.decode(tokenIds:[id],skipSpecialTokens:false),
                       visible:tokenizer.decode(tokenIds:[id],skipSpecialTokens:true), header:header,
                       suffix:template.text.tokens.flattened()[(count-header.count)..<count].asArray(Int.self)) {
                    configuration.eosTokenIds.insert(id)
                }
            }
            // A forced end delimiter can route unfinished reasoning into
            // the preview even when generation later stops normally. Only
            // the template or the model may cross that boundary.
            try await beforeInference()
            LocalGenerationProgress.advanced()
            #if DEBUG
            if let observe = Self.observePrefill {
                let disabled = Self.templateOptions(for: request)?["enable_thinking"] as? Bool == false
                observe(request.greedyLocalDecoding, disabled, parameters.temperature, promptTokens,
                        outputLimit, Self.prefillDigest(input.text.tokens.flattened().asArray(Int.self)))
            }
            MLXCompetitionEvent.report?(.prefill(promptTokens))
            #endif
            let iterator = try TokenIterator(input: input, model: context.model, parameters: parameters)
            let (events, worker) = generateTask(
                promptTokenCount: promptTokens, modelConfiguration: configuration,
                tokenizer: context.tokenizer, iterator: iterator, reasoningPrimedInside: promptPrimesReasoning
            )
            #if DEBUG
            MLXCompetitionEvent.report?(.generated(promptTokens))
            #endif
            return try await Self.consume(events, worker: worker, request: request,
                                          promptTokens: promptTokens, outputLimit: outputLimit, onText: onText)
        }
    }

    nonisolated static func consume(
        _ events: AsyncStream<Generation>, worker: Task<Void, Never>, request: ModelRequest, promptTokens: Int,
        outputLimit: Int? = nil, onText: @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput {
        // Cancelling an AsyncStream iterator closes the stream before MLX
        // can yield its final usage. Cancel the worker, not this joined reader.
        let alreadyCancelled = Task.isCancelled
        let expiry = Mutex<Task<Void, any Error>?>(nil)
        let reader = Task {
            // Start with precisely the tokens already supplied to the model.
            // Never recognize, repair or wrap a model-generated fragment.
            var text = request.localCanvasHeader?.canvasPrefix ?? ""
            var outputBytes = text.utf8.count
            var hasContent = false
            var completion: GenerateCompletionInfo?
            var responseError: ModelExecutionError?
            var superseded = false
            read: for await event in events {
                switch event {
                case .chunk(let chunk):
                    if alreadyCancelled || expiry.withLock({ $0 != nil }) { continue }
                    if !chunk.isEmpty { LocalGenerationProgress.advanced() }
                    outputBytes += chunk.utf8.count
                    if outputBytes > 1_048_576 {
                        worker.cancel()
                        responseError = .outputLimit
                        continue
                    }
                    if !hasContent && chunk.contains(where: { !$0.isWhitespace }) {
                        hasContent = true
                        #if DEBUG
                        MLXCompetitionEvent.report?(.visible)
                        #endif
                    }
                    text += chunk
                    // Strict requests are atomic. A chunk isn't proof of a
                    // complete reply and may straddle a protocol boundary.
                    if !superseded && !request.requiresCompleteOutput { await onText(chunk) }
                case .info(let info):
                    completion = info
                    #if DEBUG
                    if let report = MLXCompetitionEvent.report {
                        let stopped: Bool
                        if case .cancelled = info.stopReason { stopped = true } else { stopped = false }
                        report(.completion(promptTokens, info.generationTokenCount, cancelled: stopped))
                    }
                    #endif
                    break read
                case .reasoning, .steering, .toolCall, .rejectedToolCall:
                    if case .reasoning(let part) = event, !part.isEmpty { LocalGenerationProgress.advanced() }
                    #if DEBUG
                    Self.reviewAnswerBoundary?(false)
                    #endif
                    // Aides owns tool dispatch and only consumes model text here.
                    break
                }
                // Stop just the token loop. Drain the stream for the real
                // usage receipt and wait for outstanding GPU work below.
                if !superseded, responseError == nil,
                   request.localDraft?.isSuperseded == true {
                    superseded = true
                    worker.cancel()
                }
            }
            return (text, hasContent, completion, responseError, superseded)
        }
        // Cancellation can arrive on either side of the worker join. Its
        // final GPU work must settle, but a broken stream must not keep a
        // cancelled caller waiting indefinitely for a missing receipt.
        @Sendable func stopDrainingAfterJoin() {
            expiry.withLock { timer in
                guard timer == nil else { return }
                timer = Task {
                    await worker.value
                    try await Task.sleep(for: .seconds(1))
                    reader.cancel()
                }
            }
        }
        defer { expiry.withLock { $0 }?.cancel() }
        let (text, hasContent, completion, responseError, superseded) = await withTaskCancellationHandler {
            await worker.value
            if worker.isCancelled { stopDrainingAfterJoin() }
            return await reader.value
        } onCancel: {
            stopDrainingAfterJoin()
            worker.cancel()
        }
        // A dispatch without a completion is not evidence of token counts.
        guard let completion else {
            try Task.checkCancellation()
            throw responseError ?? ModelExecutionError.unexpectedResponse
        }
        let generated = completion.generationTokenCount
        // Being able to preview a draft does not establish its completion.
        // Delivery policy is independent of the model's reasoning setting.
        let hosted = request.recordsLocalFailureUsage || request.localDraft != nil
        let truncated = completion.stopReason == .length
        let limit = responseError == .outputLimit ||
            (truncated && (!hasContent || request.requiresCompleteOutput ||
                (hosted && !request.matchesPresentationFrame(text))))
        // Only the model's response channel is eligible for a final answer.
        // Reject ambiguous framing as a whole, never recover a suffix by
        // trimming hidden text or accepting an interrupted draft.
        let invalidFinal = request.requiresCompleteOutput &&
            (completion.stopReason != .stop || text.contains("<think>") || text.contains("</think>"))
        if Task.isCancelled || completion.stopReason == .cancelled || limit || !hasContent || invalidFinal {
            let retired = superseded && completion.stopReason == .cancelled
            let stoppedDraft = request.localDraft != nil && (limit || retired) && !Task.isCancelled
            if request.recordsLocalFailureUsage || stoppedDraft {
                throw StoppedLocalDraft(inputTokens: promptTokens, outputTokens: generated, reachedLimit: limit)
            }
            try Task.checkCancellation()
            throw limit ? ModelExecutionError.outputLimit : .unexpectedResponse
        }
        if request.requiresCompleteOutput { await onText(text) }
        #if DEBUG
        Self.reviewAnswerBoundary?(completion.stopReason == .stop && !superseded && !worker.isCancelled &&
                                   generated > 0 && generated < (outputLimit ?? request.maxOutputTokens) && responseError == nil &&
                                   !text.localizedCaseInsensitiveContains("<think") &&
                                   !text.localizedCaseInsensitiveContains("</think") && !text.contains("<|"))
        #endif
        // Do not materialize a truncated proposal even if its prefix happens
        // to be valid JSON. The matched header alone takes the normal safe
        // display fallback, with the original completion counts.
        if truncated && hosted, let header = request.presentationFallbackHeader {
            return ModelOutput(text: header, inputTokens: promptTokens, outputTokens: generated)
        }
        return ModelOutput(text: text, inputTokens: promptTokens, outputTokens: generated)
    }
    #endif

    private static let roleMarker = "<|im_start|>"

    nonisolated static func isRoleBoundary(_ id: Int, raw: String, visible: String,
                                            header: [Int], suffix: [Int]) -> Bool {
        raw == roleMarker && visible.isEmpty && header.count > 1 && header.first == id && header == suffix
    }

    /// Only the server may reselect a reviewed plan and update its dependencies and citations.
    nonisolated static func generationLimit(promptTokens: Int, contextLength: Int, requested: Int,
                                            budget: ModelRequest.GenerationBudget = .fixed) throws -> Int {
        let window: Int
        switch budget {
        case .localWindow(let approved): window = min(approved, contextLength)
        case .fixed: window = contextLength
        case .providerDefault, .subscriptionEvents: throw ModelExecutionError.invalidConfiguration
        }
        guard promptTokens >= 0, promptTokens < window, requested > 0,
              promptTokens <= window - min(requested, window / 4) else {
            throw MLXRuntimeError.contextExceeded
        }
        if case .localWindow = budget { return window - promptTokens }
        return min(requested, window - promptTokens)
    }

    #if canImport(MLX)
    /// The processor has already rendered the open assistant turn. Append
    /// text tokens without a second BOS, EOS, role or chat-template pass.
    nonisolated static func prefill(_ template: LMInput, header: PresentationHeader?,
                                    tokenizer: any MLXLMCommon.Tokenizer) throws -> LMInput {
        guard let header else { return template }
        let prefix = header.canvasPrefix
        let ids = tokenizer.encode(text: prefix, addSpecialTokens: false)
        let tokens = template.text.tokens
        guard !ids.isEmpty, tokenizer.decode(tokenIds: ids, skipSpecialTokens: false) == prefix,
              template.image == nil, template.video == nil, template.audio == nil,
              template.multimodalTokenTypes == nil, template.text.mask == nil,
              tokens.ndim == 1 || (tokens.ndim == 2 && tokens.dim(0) == 1)
        else { throw MLXRuntimeError.unsupportedModel }
        // Text-only LLM inputs are [L], Qwen's VLM processor emits [1, L].
        let suffix = MLXArray(ids).asType(tokens.dtype)
        let tail = tokens.ndim == 1 ? suffix : suffix.expandedDimensions(axis: 0)
        return LMInput(tokens: concatenated([tokens, tail], axis: -1))
    }

    nonisolated static func chatMessages(for context: ModelContext) throws -> [Chat.Message] {
        var chat = [Chat.Message.system(context.applicationInstructions)]
        for message in try context.renderedHistory() {
            chat.append(message.role == .user ? .user(message.text) : .assistant(message.text))
        }
        let images = try context.images.map { data -> UserInput.Image in
            guard let image = CIImage(data: data), !image.extent.isEmpty else {
                throw ModelExecutionError.invalidConfiguration
            }
            // The bundled processors reject any side below the patch
            // stride. Scale the inference view only, never the saved JPEG.
            let side = min(image.extent.width, image.extent.height)
            guard side < 32 else { return .ciImage(image) }
            let scale = (32 / side).rounded(.up)
            return .ciImage(image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)))
        }
        // One user turn works with templates that require alternating roles.
        chat.append(.user(try context.currentTextWithReferences(), images: images))
        return chat
    }

    private nonisolated static func metalDevice() throws -> any MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw MLXRuntimeError.noMetalDevice }
        guard let executable = Bundle.main.executableURL else { throw MLXRuntimeError.missingMetalLibrary }
        let library = executable.resolvingSymlinksInPath().deletingLastPathComponent().appending(path: "mlx.metallib")
        do {
            _ = try device.makeLibrary(URL: library)
        } catch {
            throw MLXRuntimeError.missingMetalLibrary
        }
        return device
    }

    private func shouldKeep(_ location: MLXModelLocation) -> Bool {
        switch residency {
        case .fromRequest: location.keepLoaded
        case .configured(let id): id == location.modelID
        }
    }

    private func acquire(_ modelID: String, purpose: HomeInferencePurpose? = nil) async throws {
        try Task.checkCancellation()
        if activeModel == nil {
            activeModel = modelID
            return
        }
        guard purpose != .observation else { throw MLXRuntimeError.modelInUse }
        guard queue.count < 64 else { throw MLXRuntimeError.queueFull }
        let question = purpose == .conversation
        if let homeWork, !question || homeWork.purpose == .observation {
            #if DEBUG
            if !homeWork.task.isCancelled { MLXCompetitionEvent.report?(.preempt) }
            #endif
            homeWork.task.cancel()
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(id: id, modelID: modelID, question: question, continuation: continuation)
                if !question, let index = queue.firstIndex(where: { $0.question }) {
                    queue.insert(waiter, at: index)
                } else {
                    queue.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func releaseResident(_ modelID: String) {
        if activeModel == modelID {
            discardAfterUse.insert(modelID)
        } else {
            discard(modelID)
        }
    }

    private func monitorPressure() {
        guard memoryPressure == nil else { return }
        let monitor = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global())
        monitor.setEventHandler { [weak self] in Task { await self?.relieveMemoryPressure() } }
        memoryPressure = monitor
        monitor.resume()
    }

    private func relieveMemoryPressure() {
        homeWork?.task.cancel()
        if let activeModel { discardAfterUse.insert(activeModel) }
        for id in Array(loaded.keys) where id != activeModel { discard(id) }
        Memory.clearCache()
    }

    private func finish(_ modelID: String) {
        if discardAfterUse.remove(modelID) != nil { discard(modelID) }
        loaded[modelID]?.lastUse = .now
        if queue.isEmpty {
            activeModel = nil
        } else {
            let next = queue.removeFirst()
            activeModel = next.modelID
            next.continuation.resume()
        }
        scheduleIdleUnload(modelID)
    }

    private func scheduleIdleUnload(_ modelID: String) {
        idleTasks.removeValue(forKey: modelID)?.cancel()
        guard let entry = loaded[modelID], !entry.keepLoaded, activeModel != modelID else { return }
        let deadline = entry.lastUse + Self.idleTime
        idleTasks[modelID] = Task { [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle(modelID)
        }
    }

    private func unloadIfIdle(_ modelID: String) {
        guard activeModel != modelID, let entry = loaded[modelID],
              !entry.keepLoaded, entry.lastUse + Self.idleTime <= .now else { return }
        discard(modelID)
    }

    private func discard(_ modelID: String) {
        idleTasks.removeValue(forKey: modelID)?.cancel()
        if loaded.removeValue(forKey: modelID) != nil {
            Memory.clearCache()
        }
    }

    private func availableForOtherModels(whileUsing location: MLXModelLocation) throws -> Int64 {
        guard location.directory.isFileURL, location.weightBytes > 0,
              (1...262_144).contains(location.contextLength) else {
            throw ModelExecutionError.invalidConfiguration
        }
        let configurationURL = location.directory.appending(path: "config.json")
        guard let configuration = try? Data(contentsOf: configurationURL) else {
            throw MLXRuntimeError.missingModel
        }
        let allowance = try ContextMemory.estimate(configuration, tokens: location.contextLength)
        let budget = try configureMemory()
        let weights = location.weightBytes
        let scratch = max(location.supportsImages ? 2 * Self.gib : Self.gib, weights / 5)
        guard weights <= budget, allowance <= budget - weights, scratch <= budget - weights - allowance else {
            throw MLXRuntimeError.insufficientMemory
        }
        return budget - weights - allowance - scratch
    }

    private func container(for location: MLXModelLocation, mayEvict: Bool = true) async throws -> ModelContainer {
        let spaceForOthers = try availableForOtherModels(whileUsing: location)
        idleTasks.removeValue(forKey: location.modelID)?.cancel()
        if let entry = loaded[location.modelID], entry.directory != location.directory {
            guard mayEvict else { throw MLXRuntimeError.modelInUse }
            discard(location.modelID)
        }
        var otherWeights = loaded.reduce(Int64(0)) {
            $0 + ($1.key != location.modelID ? $1.value.weightBytes : 0)
        }
        guard mayEvict || otherWeights <= spaceForOthers else { throw MLXRuntimeError.insufficientMemory }
        for candidate in loaded.sorted(by: { $0.value.lastUse < $1.value.lastUse })
            where otherWeights > spaceForOthers && candidate.key != location.modelID && !candidate.value.keepLoaded {
            discard(candidate.key)
            otherWeights -= candidate.value.weightBytes
        }
        // A pinned reviewer may yield its idle weights to the user's main
        // request. An evicted reviewer reports unavailable until warmed again.
        if otherWeights > spaceForOthers, case .configured(let id?) = residency,
           id != location.modelID, let resident = loaded[id] {
            discard(id)
            otherWeights -= resident.weightBytes
        }
        guard otherWeights <= spaceForOthers else { throw MLXRuntimeError.insufficientMemory }
        if let entry = loaded[location.modelID] {
            loaded[location.modelID]?.keepLoaded = shouldKeep(location)
            return entry.container
        }

        let model: ModelContainer
        let tokenizer = LocalTokenizerLoader()
        var progress = LoadProgressHandlers()
        #if DEBUG
        if let report = MLXCompetitionEvent.report {
            progress = .weights { update in report(.weights(update.completedUnitCount, update.totalUnitCount)) }
        }
        #endif
        do {
            model = if location.supportsImages {
                try await VLMModelFactory.shared.loadContainer(from: location.directory, using: tokenizer, progress: progress)
            } else {
                try await LLMModelFactory.shared.loadContainer(from: location.directory, using: tokenizer, progress: progress)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MLXRuntimeError.missingModel
        }
        #if DEBUG
        MLXCompetitionEvent.report?(.loaded)
        #endif
        loaded[location.modelID] = Loaded(
            directory: location.directory, container: model, weightBytes: location.weightBytes,
            lastUse: .now, keepLoaded: shouldKeep(location)
        )
        return model
    }

    private func configureMemory() throws -> Int64 {
        if let memoryBudget { return memoryBudget }
        let device = try Self.metalDevice()
        let physical = ProcessInfo.processInfo.physicalMemory
        let budget = Int64(min(physical / 5 * 4, device.recommendedMaxWorkingSetSize))
        guard budget > 0 else { throw MLXRuntimeError.unavailable }
        Memory.memoryLimit = Int(budget)
        Memory.cacheLimit = Int(min(Self.gib, budget / 8))
        memoryBudget = budget
        return budget
    }
    #endif
}

#if canImport(MLX)
private struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
        return LocalTokenizer(upstream: upstream)
    }
}

private struct LocalTokenizer: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    func applyChatTemplate(
        messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

private enum ContextMemory {
    static func estimate(_ configuration: Data, tokens: Int) throws -> Int64 {
        guard let config = try JSONSerialization.jsonObject(with: configuration) as? [String: Any] else {
            throw MLXRuntimeError.missingModel
        }
        // This MLX Swift LM release's Idefics3 processor uses a fixed image and token layout
        // that does not match SmolVLM checkpoints. An incompatible shape traps in MLX.
        guard config["model_type"] as? String != "idefics3" else { throw MLXRuntimeError.unsupportedModel }
        let text = config["text_config"] as? [String: Any] ?? config
        let layers = text["num_hidden_layers"] as? Int ?? 64
        let heads = text["num_attention_heads"] as? Int ?? 32
        let keyValueHeads = text["num_key_value_heads"] as? Int ?? heads
        let width = text["head_dim"] as? Int ?? (text["hidden_size"] as? Int ?? 4_096) / max(1, heads)
        guard (1...512).contains(layers), (1...512).contains(keyValueHeads), (1...2_048).contains(width) else {
            throw MLXRuntimeError.missingModel
        }
        let kinds = text["layer_types"] as? [String]
        let attentionLayers = kinds?.count == layers && kinds?.allSatisfy {
            $0 == "linear_attention" || $0 == "full_attention"
        } == true ? kinds?.filter { $0 == "full_attention" }.count ?? layers : layers
        let bytesPerElement = (text["dtype"] as? String ?? text["torch_dtype"] as? String) == "float32" ? 4 : 2
        // Two buffers, one for keys and one for values. Reserve one cache allocation block for growth.
        let capacity = Int64(tokens + 256)
        let attention = Int64(attentionLayers) * Int64(keyValueHeads) * Int64(width)
            * capacity * Int64(bytesPerElement * 2)
        guard let indexWidth = text["indexer_head_dim"] as? Int, (1...2_048).contains(indexWidth),
              let ratio = text["indexer_compress_ratio"] as? Int, ratio > 0 else { return attention }
        // Sparse attention holds raw and pooled indexer keys plus image positions.
        let indexKeys = (capacity + capacity / Int64(ratio)) * Int64(indexWidth * bytesPerElement)
        let imagePositions = capacity * 3 * 4
        return attention + Int64(attentionLayers) * (indexKeys + imagePositions)
    }
}
#endif
