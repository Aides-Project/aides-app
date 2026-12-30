import Foundation

extension ModelClient {
    func generateCompatibleChat(
        _ request: ModelRequest, onText: (@Sendable (String) async -> Void)? = nil
    ) async throws -> ModelOutput {
        guard let method = request.cloudMethod, method.supportsTextModel(request.model),
              let base = URL(string: method.endpoint), let host = base.host else {
            throw ModelExecutionError.invalidConfiguration
        }
        let endpoint = try request.modelEndpoint(
            route: base.path + "/chat/completions", acceptedBases: [base.path], officialHost: host
        )
        let headers = ["Authorization": "Bearer " + (try request.checkedAPIKey())]
        var messages = try WireMessage.encodeConversation(request.context)
        messages.insert(WireMessage(role: "system", content: request.context.applicationInstructions), at: 0)
        let usesCompletionLimit = request.provider == .xAI || request.provider == .miniMax
        let input = CompatibleChatInput(
            model: request.model, messages: messages,
            maxTokens: usesCompletionLimit ? nil : request.maxOutputTokens,
            maxCompletionTokens: usesCompletionLimit ? request.maxOutputTokens : nil,
            reasoningSplit: request.provider == .miniMax ? true : nil,
            stream: onText != nil, streamOptions: onText.map { _ in .init() }
        )
        // The wire format deliberately contains no executable tools, provider
        // assistants, file references, hosted search, or upstream chat ID.
        if let onText {
            let http = try modelPOST(endpoint, payload: input, headers: headers, accept: "text/event-stream")
            let events = CompatibleChatStream(onText: onText)
            let bytes = try await exchangeLines(http) { line in
                try await events.consume(line, rejectRefusal: request.rejectsProviderRefusal)
            }
            return try await events.result(networkBytes: bytes + (http.httpBody?.count ?? 0))
        }
        let (response, bytes) = try await post(
            endpoint, payload: input, headers: headers, expecting: CompatibleChatOutput.self
        )
        try response.checkError()
        if request.rejectsProviderRefusal { try response.checkForRefusal() }
        guard let choice = response.choices?.first, let message = choice.message, message.role == "assistant" else {
            throw ModelExecutionError.unexpectedResponse
        }
        return try response.result(text: message.content ?? message.refusal ?? "", reason: choice.finishReason, bytes: bytes)
    }
}

private struct CompatibleChatInput: Encodable {
    struct StreamingOptions: Encodable {
        let includeUsage = true
        enum CodingKeys: String, CodingKey { case includeUsage = "include_usage" }
    }

    let model: String
    let messages: [WireMessage]
    let maxTokens: Int?
    let maxCompletionTokens: Int?
    let reasoningSplit: Bool?
    let stream: Bool
    let streamOptions: StreamingOptions?

    enum CodingKeys: String, CodingKey {
        case model, messages, stream
        case maxTokens = "max_tokens"
        case maxCompletionTokens = "max_completion_tokens"
        case reasoningSplit = "reasoning_split"
        case streamOptions = "stream_options"
    }
}

private struct CompatibleChatOutput: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable {
            let role: String?
            let content: String?
            let refusal: String?
        }

        let message: Message?
        let delta: Message?
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message, delta
            case finishReason = "finish_reason"
        }
    }

    struct Usage: Decodable {
        let input: Int?
        let output: Int?
        enum CodingKeys: String, CodingKey {
            case input = "prompt_tokens"
            case output = "completion_tokens"
        }
    }

    struct ProviderError: Decodable {}
    let choices: [Choice]?
    let usage: Usage?
    let baseStatus: MiniMaxStatus?
    let error: ProviderError?
    enum CodingKeys: String, CodingKey {
        case choices, usage, error
        case baseStatus = "base_resp"
    }

    func checkError() throws {
        try baseStatus?.check()
        if error != nil { throw ModelExecutionError.rejected }
    }

    func checkForRefusal() throws {
        guard (choices?.count ?? 0) <= 1, choices?.contains(where: {
            $0.message?.refusal != nil || $0.delta?.refusal != nil ||
                $0.finishReason == "refusal" || $0.finishReason == "content_filter"
        }) != true else { throw ModelExecutionError.rejected }
    }

    func result(text: String, reason: String?, bytes: Int) throws -> ModelOutput {
        switch reason {
        case "length": throw ModelExecutionError.outputLimit
        case "stop":
            guard !text.isEmpty else { throw ModelExecutionError.unexpectedResponse }
            return .init(text: text, inputTokens: usage?.input, outputTokens: usage?.output, networkBytes: bytes)
        case "content_filter", "tool_calls", "function_call": throw ModelExecutionError.rejected
        default: throw ModelExecutionError.unexpectedResponse
        }
    }
}

private actor CompatibleChatStream {
    let onText: @Sendable (String) async -> Void
    private var text = ""
    private var finishReason: String?
    private var resultEvent: CompatibleChatOutput?
    private var usageEvent: CompatibleChatOutput?

    init(onText: @escaping @Sendable (String) async -> Void) { self.onText = onText }

    func consume(_ line: Data, rejectRefusal: Bool) async throws {
        let prefix = Data("data:".utf8)
        guard line.starts(with: prefix) else { return }
        let payload = Data(line.dropFirst(prefix.count))
        if String(decoding: payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" { return }
        guard let event = try? JSONDecoder().decode(CompatibleChatOutput.self, from: payload) else {
            throw ModelExecutionError.unexpectedResponse
        }
        try event.checkError()
        if rejectRefusal { try event.checkForRefusal() }
        if event.usage != nil { usageEvent = event }
        if let choice = event.choices?.first {
            if let chunk = choice.delta?.content ?? choice.delta?.refusal, !chunk.isEmpty {
                text += chunk
                await onText(chunk)
            }
            if let reason = choice.finishReason, !reason.isEmpty {
                finishReason = reason
                resultEvent = event
            }
        }
    }

    func result(networkBytes: Int) throws -> ModelOutput {
        guard let event = usageEvent ?? resultEvent, finishReason != nil else {
            throw ModelExecutionError.unavailable
        }
        return try event.result(text: text, reason: finishReason, bytes: networkBytes)
    }
}
