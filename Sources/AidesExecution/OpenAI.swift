import AidesCore
import Foundation

extension ModelClient {
    func generateOpenAI(_ request: ModelRequest) async throws -> ModelOutput {
        let endpoint = try request.modelEndpoint(
            route: "/v1/responses",
            acceptedBases: ["", "/v1"],
            officialHost: "api.openai.com"
        )
        if let functions = request.context.responseFunctions {
            return try await generateWithFunctions(request, endpoint: endpoint, functions: functions)
        }
        let http = try modelPOST(
            endpoint,
            payload: OpenAIInput(
                model: request.model,
                instructions: request.context.applicationInstructions,
                input: try WireMessage.encodeConversation(request.context, textBlockType: .inputText),
                maxOutputTokens: request.maxOutputTokens
            ),
            headers: ["Authorization": "Bearer " + (try request.checkedAPIKey())]
        )
        let payload = try await exchange(http)
        try Task.checkCancellation()
        let response = try ModelTransport.decode(OpenAIOutput.self, from: payload)
        if request.requiresSingleDecision && response.status == "completed" {
            guard let frame = try? ComponentJSONDocument.decode(payload.body, path: "decision") else {
                throw ModelExecutionError.rejected
            }
            try validateSingleMessage(frame, requireItemStatus: false)
        }
        let networkBytes = (http.httpBody?.count ?? 0) + payload.body.count
        // Never flatten a typed refusal into a possible JSON instruction
        // or evidence report, even if another content item looks valid.
        if request.rejectsProviderRefusal && response.output?.contains(where: \.refused) == true {
            throw ModelExecutionError.rejected
        }
        return try response.modelOutput(networkBytes: networkBytes)
    }

    func generateChatGPT(
        _ request: ModelRequest, onText: @escaping @Sendable (String) async -> Void
    ) async throws -> ModelOutput {
        guard let token = request.apiKey else { throw ModelExecutionError.unauthorized }
        var http = URLRequest(url: URL(string: ChatGPTPlan.resource + "/responses")!)
        http.httpMethod = "POST"
        http.setValue("Bearer " + (try ChatGPTPlan.bearer(token)), forHTTPHeaderField: "Authorization")
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        http.httpBody = try JSONEncoder().encode(OpenAIInput(
            model: request.model, instructions: request.context.applicationInstructions,
            input: try WireMessage.encodeConversation(request.context, textBlockType: .inputText),
            maxOutputTokens: nil, stream: true
        ))
        let events = OpenAIStream(onText: onText,
                                  singleMessage: request.requiresSingleToolMessage || request.requiresSingleDecision,
                                  requireItemStatus: request.requiresSingleToolMessage)
        let bytes = try await exchangeLines(http) { line in
            try await events.consume(line, rejectRefusal: request.rejectsProviderRefusal)
        }
        return try await events.result(networkBytes: bytes + (http.httpBody?.count ?? 0))
    }
}

/// A text command has exactly one author and one content part. Provider
/// tools, typed refusals and partial siblings are not text to concatenate.
private func validateSingleMessage(_ response: ComponentJSON, requireItemStatus: Bool,
                                   accumulated: String = "") throws {
    guard response["status"]?.stringValue == "completed",
          response["error"] ?? .null == .null, response["refusal"] ?? .null == .null,
          response["incomplete_details"] ?? .null == .null,
          let output = response["output"]?.arrayValue else { throw ModelExecutionError.rejected }
    let visible = output.filter { $0["type"]?.stringValue != "reasoning" }
    guard visible.count == 1, let item = visible.first,
          item["type"]?.stringValue == "message", item["role"]?.stringValue == "assistant",
          item["refusal"] ?? .null == .null,
          item["status"]?.stringValue == "completed" || (!requireItemStatus && item["status"] == nil),
          let parts = item["content"]?.arrayValue, parts.count == 1,
          let part = parts.first, part["type"]?.stringValue == "output_text",
          let text = part["text"]?.stringValue,
          accumulated.isEmpty || accumulated.utf8.elementsEqual(text.utf8)
    else { throw ModelExecutionError.rejected }
}

private actor OpenAIStream {
    struct Event: Decodable {
        let type: String
        let delta: String?
        let response: OpenAIOutput?
        let code: String?
    }

    let onText: @Sendable (String) async -> Void
    let singleMessage: Bool
    let requireItemStatus: Bool
    private var completed: OpenAIOutput?
    private var accumulated = ""

    init(onText: @escaping @Sendable (String) async -> Void, singleMessage: Bool, requireItemStatus: Bool) {
        self.requireItemStatus = requireItemStatus
        self.onText = onText
        self.singleMessage = singleMessage
    }

    func consume(_ line: Data, rejectRefusal: Bool) async throws {
        let prefix = Data("data:".utf8)
        guard line.starts(with: prefix) else { return }
        let payload = Data(line.dropFirst(prefix.count))
        if String(decoding: payload, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" { return }
        let event = try JSONDecoder().decode(Event.self, from: payload)
        if singleMessage {
            guard completed == nil, !event.type.hasPrefix("response.function_call_arguments."),
                  let frame = try? ComponentJSONDocument.decode(payload, path: "subscription") else {
                throw ModelExecutionError.unexpectedResponse
            }
            if let item = frame["item"], !["message", "reasoning"].contains(item["type"]?.stringValue ?? "") {
                throw ModelExecutionError.unexpectedResponse
            }
            if event.type == "response.output_text.delta" { accumulated += event.delta ?? "" }
            if event.type == "response.completed" {
                // No implicit switch to provider functions, even if the
                // same stream also contains a valid-looking text command.
                guard let response = frame["response"] else { throw ModelExecutionError.rejected }
                try validateSingleMessage(response, requireItemStatus: requireItemStatus, accumulated: accumulated)
            }
        }
        if rejectRefusal {
            // Check before flattening blocks. A later text chunk or completed
            // response cannot turn a typed refusal into a research report.
            guard !event.type.hasPrefix("response.refusal."),
                  event.response?.output?.contains(where: \.refused) != true else {
                throw ModelExecutionError.rejected
            }
            if event.type.hasPrefix("response.content_part.") || event.type.hasPrefix("response.output_item.") {
                struct Fragment: Decodable {
                    let part: OpenAIOutput.Item.Content?
                    let item: OpenAIOutput.Item?
                }
                let fragment = try JSONDecoder().decode(Fragment.self, from: payload)
                if fragment.part?.refused == true || fragment.item?.refused == true { throw ModelExecutionError.rejected }
            }
        }
        switch event.type {
        case "response.output_text.delta", "response.refusal.delta":
            if !rejectRefusal, let delta = event.delta { await onText(delta) }
        case "response.completed":
            guard let response = event.response else { throw ModelExecutionError.unexpectedResponse }
            completed = response
        case "response.incomplete":
            throw ModelExecutionError.outputLimit
        case "error", "response.failed":
            let codes = [event.code, event.response?.error?.code]
            if codes.contains("subscription_sharing_usage_limit_exceeded") {
                throw ModelExecutionError.rateLimited
            }
            if codes.contains("context_length_exceeded") {
                throw ModelExecutionError.inputLimit
            }
            throw ModelExecutionError.rejected
        default: break
        }
    }

    func result(networkBytes: Int) throws -> ModelOutput {
        guard let completed else { throw ModelExecutionError.unavailable }
        return try completed.modelOutput(networkBytes: networkBytes)
    }
}

private struct OpenAIInput: Encodable {
    let model: String
    let instructions: String
    let input: [WireMessage]
    let maxOutputTokens: Int?
    var stream: Bool? = nil
    let store = false

    enum CodingKeys: String, CodingKey {
        case model, instructions, input, store, stream
        case maxOutputTokens = "max_output_tokens"
    }
}

private struct OpenAIOutput: Decodable {
    struct Item: Decodable {
        struct Content: Decodable {
            let type: String
            let text: String?
            let refusal: String?
            var refused: Bool { type == "refusal" || refusal != nil }
        }

        let type: String
        let role: String?
        let content: [Content]?
        var refused: Bool { type == "refusal" || content?.contains(where: \.refused) == true }
    }

    struct IncompleteDetails: Decodable {
        let reason: String?
    }

    struct Usage: Decodable {
        let inputTokens: Int
        let outputTokens: Int

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
        }
    }

    let status: String
    let incompleteDetails: IncompleteDetails?
    let output: [Item]?
    let usage: Usage?
    struct Failure: Decodable { let code: String? }
    let error: Failure?

    enum CodingKeys: String, CodingKey {
        case status, output, usage, error
        case incompleteDetails = "incomplete_details"
    }

    func modelOutput(networkBytes: Int) throws -> ModelOutput {
        if status == "failed", error?.code == "context_length_exceeded" {
            throw ModelExecutionError.inputLimit
        }
        if status == "incomplete", incompleteDetails?.reason == "max_output_tokens" {
            throw ModelExecutionError.outputLimit
        }
        guard status == "completed" else { throw ModelExecutionError.rejected }
        let text = (output ?? [])
            .filter { $0.type == "message" && $0.role == "assistant" }
            .flatMap { $0.content ?? [] }
            .compactMap { content in
                switch content.type {
                case "output_text": content.text
                case "refusal": content.refusal
                default: nil
                }
            }
            .joined(separator: "\n")
        guard !text.isEmpty else { throw ModelExecutionError.unexpectedResponse }
        return ModelOutput(
            text: text, inputTokens: usage?.inputTokens, outputTokens: usage?.outputTokens, networkBytes: networkBytes
        )
    }
}
