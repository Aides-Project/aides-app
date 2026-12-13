import Foundation

public struct ModelClient: Sendable {
    typealias Exchange = @Sendable (URLRequest) async throws -> HTTPPayload

    typealias LineExchange = @Sendable (URLRequest, @escaping @Sendable (Data) async throws -> Void) async throws -> Int
    typealias LocalGenerate = @Sendable (
        ModelRequest, MLXModelLocation, @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput

    let exchange: Exchange
    let exchangeLines: LineExchange
    private let localGenerate: LocalGenerate?
    private var beforeDispatch: @Sendable () async throws -> Void = {}

    /// The caller owns policy. Run its check after HTTP encoding or MLX template fitting.
    public func checkingDispatch(_ check: @escaping @Sendable () async throws -> Void) -> Self {
        var guarded = Self(exchange: { request in
            try await check()
            return try await exchange(request)
        }, exchangeLines: { request, receive in
            try await check()
            return try await exchangeLines(request, receive)
        }, localGenerate: localGenerate)
        guarded.beforeDispatch = check
        return guarded
    }

    public init() {
        self.init(exchange: ModelTransport.exchange)
    }

    init(exchange: @escaping Exchange) {
        self.init(exchange: exchange, exchangeLines: ModelTransport.exchangeLines)
    }

    init(exchange: @escaping Exchange, exchangeLines: @escaping LineExchange) {
        self.init(exchange: exchange, exchangeLines: exchangeLines, localGenerate: nil)
    }

    init(exchange: @escaping Exchange, exchangeLines: @escaping LineExchange, localGenerate: LocalGenerate?) {
        self.exchange = exchange
        self.exchangeLines = exchangeLines
        self.localGenerate = localGenerate
    }

    public func generate(_ request: ModelRequest) async throws -> ModelOutput {
        try Task.checkCancellation()
        try request.validate()
        if request.provider == .stub { try await beforeDispatch() }
        return switch request.provider {
        case .stub:
            stubResponse(request)
        case .mlx:
            try await generateLocal(request, onText: { _ in })
        case .openAI:
            try await generateOpenAI(request)
        case .chatGPT:
            try await generateChatGPT(request) { _ in }
        case .anthropic:
            try await generateAnthropic(request)
        case .qwen:
            try await generateCompatibleChat(request, onText: { _ in })
        case .xAI, .gemini, .deepSeek, .miniMax:
            try await generateCompatibleChat(request)
        }
    }

    /// Delivers visible text chunks for streaming providers.
    public func generateStreaming(
        _ request: ModelRequest, onText: @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput {
        try Task.checkCancellation()
        try request.validate()
        #if DEBUG
        // A controllable stream for the isolated stop/restart walkthrough. No wall-clock race.
        if request.provider == .stub, request.model == "context-pause-fixture" {
            try await beforeDispatch()
            await onText("Pending fixture draft")
            let pause = AsyncStream<Void>.makeStream()
            defer { pause.continuation.finish() }
            for await _ in pause.stream { try Task.checkCancellation() }
            throw CancellationError()
        }
        #endif
        switch request.provider {
        case .mlx:
            return try await generateLocal(request, onText: onText)
        case .chatGPT:
            return try await generateChatGPT(request, onText: onText)
        case .qwen, .xAI, .gemini, .deepSeek, .miniMax:
            return try await generateCompatibleChat(request, onText: onText)
        default:
            return try await generate(request)
        }
    }

    private func generateLocal(
        _ request: ModelRequest, onText: @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput {
        guard let location = request.localModel else { throw ModelExecutionError.invalidConfiguration }
        if let localGenerate {
            try await beforeDispatch()
            return try await localGenerate(request, location, onText)
        }
        return try await MLXRuntime.shared.generate(request, local: location, beforeInference: beforeDispatch, onText: onText)
    }

    private func stubResponse(_ request: ModelRequest) -> ModelOutput {
        let input = request.messages.last(where: { $0.role == .user })?.text ?? ""
        #if DEBUG
        if request.model == "context-fixture", let context = request.context {
            let text: String
            if let catalog = context.blocks.first(where: { $0.kind == .progress && $0.label.hasPrefix("Lookup ") }) {
                var reads: [String] = []
                if catalog.label.contains("1/3") {
                    if catalog.text.contains("s1 ") { reads.append(#"{"op":"load_skill","handle":"s1"}"#) }
                    if catalog.text.contains("r1 ") {
                        reads.append(#"{"op":"search_resources","handle":"r1","query":"验收标准"}"#)
                    }
                }
                text = reads.isEmpty ? #"{"action":"answer"}"# : "{\"requests\":[" + reads.joined(separator: ",") + "]}"
            } else if let source = context.blocks.first(where: { $0.kind == .reference }) {
                let draft = context.attachments.compactMap(\.text).joined()
                let missing = source.text.split(separator: "、").filter { !draft.contains($0) }.joined(separator: "、")
                text = "模拟核对 [\(source.citation)] · " + source.text + (draft.isEmpty || missing.isEmpty ? "" :
                    "\n\n稿件未记录「" + missing + "」的验证，不能据此判断测试失败。")
            } else { text = "模拟回复 · " + input }
            return ModelOutput(text: text, inputTokens: nil, outputTokens: nil)
        }
        #endif
        let text = String("Test model received: \(input)".prefix(request.maxOutputTokens))
        return ModelOutput(text: text, inputTokens: nil, outputTokens: nil)
    }

}
