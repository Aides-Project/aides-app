import Foundation

#if DEBUG
/// Timestamp-only markers for serial runs of scripts/test-context-latency.py.
package enum ContextFixtureTiming: String {
    case committed, validating, validated, prepare, dispatch, text

    static let enabled = ProcessInfo.processInfo.environment["AIDES_TEST_CONTEXT_LATENCY"] == "1"

    package func record(_ model: String) {
        guard Self.enabled, model == "context-fixture" || model == "context-stream-fixture" else { return }
        let ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try? FileHandle.standardError.write(contentsOf: Data("AIDES_LATENCY \(rawValue) \(ns)\n".utf8))
    }
}
#endif

public struct ModelClient: Sendable {
    #if DEBUG
    /// In-process fixture only. Runs after the same dispatch authorization as MLX.
    @TaskLocal package static var stubReceiver: (@Sendable (ModelRequest) async throws -> ModelOutput)?
    #endif
    typealias Exchange = @Sendable (URLRequest) async throws -> HTTPPayload

    typealias LineExchange = @Sendable (URLRequest, @escaping @Sendable (Data) async throws -> Void) async throws -> Int
    typealias LocalGenerate = @Sendable (
        ModelRequest, MLXModelLocation, @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput

    let exchange: Exchange
    let exchangeLines: LineExchange
    let exchangeResponseEvents: LineExchange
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
        }, localGenerate: localGenerate, exchangeResponseEvents: { request, receive in
            try await check()
            return try await exchangeResponseEvents(request, receive)
        })
        guarded.beforeDispatch = check
        return guarded
    }

    public init() {
        self.init(exchange: ModelTransport.exchange)
    }

    init(exchange: @escaping Exchange) {
        self.init(exchange: exchange, exchangeLines: ModelTransport.exchangeLines, localGenerate: nil,
                  exchangeResponseEvents: ModelTransport.exchangeResponseEvents)
    }

    init(exchange: @escaping Exchange, exchangeLines: @escaping LineExchange) {
        self.init(exchange: exchange, exchangeLines: exchangeLines, localGenerate: nil)
    }

    init(exchange: @escaping Exchange, exchangeLines: @escaping LineExchange, localGenerate: LocalGenerate?,
         exchangeResponseEvents: LineExchange? = nil) {
        self.exchange = exchange
        self.exchangeLines = exchangeLines
        // A synthetic exchange is authoritative for both modes unless its
        // fixture explicitly checks which one the admitted request chose.
        self.exchangeResponseEvents = exchangeResponseEvents ?? exchangeLines
        self.localGenerate = localGenerate
    }

    public func generate(_ request: ModelRequest) async throws -> ModelOutput {
        try await dispatch(request, onText: nil)
    }

    /// Delivers visible text chunks for streaming providers.
    public func generateStreaming(
        _ request: ModelRequest, onText: @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput {
        try await dispatch(request, onText: onText)
    }

    private func dispatch(
        _ request: ModelRequest, onText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelOutput {
        try Task.checkCancellation()
        try request.validate()
        let receive: @Sendable (String) async -> Void = onText ?? { _ in }
        switch request.provider {
        case .stub:
            try await beforeDispatch()
            #if DEBUG
            if let receive = Self.stubReceiver { return try await receive(request) }
            ContextFixtureTiming.dispatch.record(request.model)
            if ContextFixtureTiming.enabled, request.model == "context-stream-fixture", let onText {
                let first = "We begin at noon."
                let rest = " We finish at two."
                try await Task.sleep(for: .milliseconds(30))
                ContextFixtureTiming.text.record(request.model)
                await onText(first)
                // The paired preview endpoint can be asleep for 160 ms.
                try await Task.sleep(for: .milliseconds(450))
                await onText(rest)
                return ModelOutput(text: first + rest, inputTokens: nil, outputTokens: nil)
            }
            if request.model == "translation-fixture" { return try translationFixture(request) }
            if request.model == "reading-fixture", request.requiresCompleteOutput,
               request.context.applicationInstructions.hasPrefix("AIDES-PROJECT-EDITS/1 "),
               let targets = request.context.blocks.first(where: { $0.kind == .reference && $0.citation == "ProjectTargets" }) {
                return try readingFixture(request.context, targets: targets.text)
            }
            if request.model == "context-pause-fixture", let onText {
                await onText("Pending fixture draft")
                try await pauseFixture()
            }
            if ["loop-fixture", "loop-preview-fixture", "loop-crash-fixture"].contains(request.model) {
                // Pace the interactive walkthrough only. Assertions use committed events, never a timer.
                if request.model == "loop-preview-fixture", request.context.blocks.contains(where: { $0.kind == .progress }) {
                    try await Task.sleep(for: .milliseconds(1300))
                }
                return try await loopFixture(request.context, interrupt: request.model == "loop-crash-fixture")
            }
            #endif
            return stubResponse(request)
        case .mlx:
            return try await generateLocal(request, onText: receive)
        case .openAI:
            return try await generateOpenAI(request)
        case .anthropic:
            return try await generateAnthropic(request)
        // These routes use event streams even when the caller only needs the final answer.
        case .chatGPT:
            return try await generateChatGPT(request, onText: receive)
        case .qwen:
            return try await generateCompatibleChat(request, onText: receive)
        case .xAI, .gemini, .deepSeek, .miniMax:
            return try await generateCompatibleChat(request, onText: onText)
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
        let context = request.context
        let input = context.currentMessage.text
        #if DEBUG
        if request.model == "context-fixture",
           let facts = context.blocks.first(where: { $0.kind == .progress && $0.label == "Verified project operations" }) {
            return ModelOutput(text: facts.text, inputTokens: 10, outputTokens: 10)
        }
        if request.model == "context-fixture" {
            let text: String
            // A reply with missing evidence carries "Lookup status", not a planning catalog.
            if let catalog = context.blocks.first(where: {
                $0.kind == .progress && $0.label.hasPrefix("Lookup ") && $0.label.hasSuffix(" · catalog")
            }) {
                var reads: [String] = []
                if catalog.label == "Lookup 1 · catalog" {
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

    #if DEBUG
    /// Synthetic proposal only. The host still validates the offer, plans and verifies each edit.
    private func readingFixture(_ context: ModelContext, targets: String) throws -> ModelOutput {
        let header = context.applicationInstructions.prefix { $0 != "\n" }.split(separator: " ")
        guard header.count == 2, !context.applicationInstructions.contains("Contents withheld.") else {
            throw ModelExecutionError.unexpectedResponse
        }
        let rows = try JSONDecoder().decode([[String: String]].self, from: Data(targets.utf8))
        let edits = try rows.map { row -> [String: String] in
            guard let ref = row["ref"] else { throw ModelExecutionError.unexpectedResponse }
            guard let text = row["original"] ?? row["excerpt"] else {
                return ["ref": ref, "op": "create", "new": "after\n"]
            }
            guard text.contains("before") else { throw ModelExecutionError.unexpectedResponse }
            return ["ref": ref, "op": "modify", "old": "before", "new": "after"]
        }
        let data = try JSONSerialization.data(withJSONObject: ["offer": String(header[1]), "edits": edits])
        return ModelOutput(text: String(decoding: data, as: UTF8.self), inputTokens: nil, outputTokens: nil)
    }

    private func pauseFixture() async throws -> Never {
        let pause = AsyncStream<Void>.makeStream()
        defer { pause.continuation.finish() }
        for await _ in pause.stream { try Task.checkCancellation() }
        throw CancellationError()
    }

    /// Synthetic provider for scripts/test-context.py. Real catalog discovery, search,
    /// version checks and citation assembly must have happened outside this fixture.
    private func loopFixture(_ context: ModelContext, interrupt: Bool) async throws -> ModelOutput {
        let input = try context.reviewableText()
        guard !input.contains("OTHER-AREA-83"), !input.contains("SIBLING-47") else {
            throw ModelExecutionError.rejected
        }
        func output(_ text: String) -> ModelOutput {
            ModelOutput(text: text, inputTokens: nil, outputTokens: nil)
        }
        if let catalog = context.blocks.first(where: { $0.kind == .progress && $0.label.hasPrefix("Lookup ") &&
            $0.label.hasSuffix(" · catalog") }) {
            func handle(_ name: String) throws -> String {
                guard let line = catalog.text.split(separator: "\n").first(where: { $0.hasSuffix(" " + name) }),
                      let token = line.split(separator: " ").first, token.hasPrefix("r") else {
                    throw ModelExecutionError.invalidConfiguration
                }
                return String(token)
            }
            let spec = try handle("验收标准.md")
            let record = try handle("report.md")
            // A restored attempt gets new handles. Stop planning once the retry fills the gap.
            let restored = interrupt && spec.contains("-") && record.contains("-")
            if restored && catalog.text.contains("search_resources \(record): hit") {
                guard catalog.text.contains("重新连接"), !catalog.text.contains("Missing evidence:") else {
                    throw ModelExecutionError.unexpectedResponse
                }
                return output(#"{"action":"answer"}"#)
            }
            if !restored && catalog.label == "Lookup 1 · catalog" {
                return output("""
                {"requests":[{"op":"search_resources","handle":"\(spec)","query":"断网恢复"},
                {"op":"search_resources","handle":"\(record)","query":"断网恢复"}]}
                """)
            }
            if restored || catalog.label == "Lookup 2 · catalog" {
                // An unconditional second canned lookup would let a lost observation pass.
                guard catalog.text.contains("search_resources \(spec): hit"),
                      catalog.text.contains("search_resources \(record): noMatch"),
                      catalog.text.contains("Missing evidence: \(record)"),
                      catalog.text.contains("离线启动、断网恢复") else {
                    throw ModelExecutionError.unexpectedResponse
                }
                if interrupt && !restored { try await pauseFixture() }
                return output("""
                {"requests":[{"op":"search_resources","handle":"\(record)","query":"重新连接"}]}
                """)
            }
            return output(#"{"action":"answer"}"#)
        }
        let sources = context.blocks.filter { $0.kind == .reference }
        guard let spec = sources.first(where: { $0.label.hasPrefix("验收标准.md") && $0.text.contains("断网恢复") })
        else { return output("模拟回复 · " + context.currentMessage.text) }
        let requirement = "模拟核对 · 规范要求验证断网恢复 [\(spec.citation)]。"
        if let record = sources.first(where: { $0.label.hasPrefix("report.md") && $0.text.contains("重新连接") }) {
            return output(requirement + "记录写明「\(record.text)」[\(record.citation)]。还需补充重连后的数据一致性检查。")
        }
        return output(requirement + "没有找到重连记录，证据不足。请补充重连日志后再核验。")
    }
    #endif
}
