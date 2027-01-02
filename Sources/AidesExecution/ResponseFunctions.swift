import AidesCore
import Foundation

/// A provider call is never synthesized from answer text. It carries no
/// authority and must still pass the server's live action validation.
package struct ResponseFunctionCall: Sendable {
    package let id: String
    package let name: String
    package let arguments: String
}

package struct ResponseFunctions: Sendable {
    private let extendedTerminal: Bool
    private let reviewedNavigation: Bool
    private let multipleCalls: Bool
    private let originalBlockCount: Int?
    private let tools: [ComponentJSON]
    private let replay: [Int: ResponseFunctionCall]
    #if DEBUG
    package var syntheticDeviceCitation: String?
    #endif

    package init(tools: [ComponentJSON], replay: [Int: ResponseFunctionCall], extendedTerminal: Bool = false,
                 originalBlockCount: Int? = nil, reviewedNavigation: Bool = false, multipleCalls: Bool = false) {
        self.originalBlockCount = originalBlockCount
        self.reviewedNavigation = reviewedNavigation
        self.multipleCalls = multipleCalls
        self.extendedTerminal = extendedTerminal
        self.tools = tools
        self.replay = replay
    }

    /// Only the public identifiers in this request. Descriptions, argument
    /// schemas, continuation handles and provider replay are private.
    package var publicToolNames: [String] {
        tools.compactMap { item in
            guard item["type"] == .string("function"), let name = item["name"]?.stringValue else { return nil }
            switch name {
            case "search_web", "open_url", "read_result", "continue_lookup",
                 "terminal_start", "terminal_start_in", "terminal_read", "terminal_write",
                 "terminal_stop", "terminal_resize", "terminal_scrollback",
                 "catalog", "areas", "filter_catalog", "chats", "read", "read_pages",
                 "find_message", "find_message_pages", "next", "next_pages", "previous", "previous_pages":
                return name
            default: return nil
            }
        }
    }

    private func argumentLimit(for name: String) -> Int {
        // Current hosts validate each argument against the offered action.
        // Preserve the original wire contract for earlier grants.
        if reviewedNavigation || multipleCalls { return ModelTransport.maximumResponseBytes }
        if extendedTerminal && ["terminal_start", "terminal_start_in", "terminal_write"].contains(name) {
            return 32 * 1024
        }
        return 4096
    }

    // Used for both local review/fit and the actual provider body. No remote
    // conversation ID, saved response, or opaque history is consulted.
    func payload(in context: ModelContext) throws -> [String: ComponentJSON] {
        guard !context.localOnly, context.currentMessage.role == .user else { throw ModelExecutionError.invalidConfiguration }
        var items: [ComponentJSON]
        var blocks = context.blocks[...]
        if let count = originalBlockCount {
            guard (0...blocks.count).contains(count) else { throw ModelExecutionError.invalidConfiguration }
            var base = context.including(Array(blocks.prefix(count)), localOnly: false, removalOrder: [])
            base.responseFunctions = nil
            let messages = try WireMessage.encodeConversation(base, textBlockType: .inputText)
            items = try JSONDecoder().decode([ComponentJSON].self, from: JSONEncoder().encode(messages))
            blocks = blocks.dropFirst(count)
        } else {
            guard context.history.isEmpty, context.preference == nil, context.userUpdates.isEmpty,
                  context.attachments.isEmpty, context.excerpts.isEmpty else { throw ModelExecutionError.invalidConfiguration }
            items = [.object(["role": .string("user"), "content": .string(context.currentMessage.text)])]
        }
        #if DEBUG
        if let citation = syntheticDeviceCitation {
            guard let device = blocks.first, device.citation == citation, device.kind == .progress,
                  let reference = try context.referenceBlocks().first else { throw ModelExecutionError.invalidConfiguration }
            items = [.object(["role": .string("user"), "content": .array([
                .object(["type": .string("input_text"), "text": .string(reference)]),
                .object(["type": .string("input_text"), "text": .string(context.currentMessage.text)])
            ])])]
            blocks = blocks.dropFirst()
        }
        #endif
        for (index, block) in blocks.enumerated() {
            guard block.kind == .progress, block.citation == "tool\(index + 1)" else {
                throw ModelExecutionError.invalidConfiguration
            }
            if let call = replay[index + 1] {
                items.append(.object(["type": .string("function_call"), "name": .string(call.name),
                                      "call_id": .string(call.id), "arguments": .string(call.arguments)]))
                items.append(.object(["type": .string("function_call_output"), "call_id": .string(call.id),
                                      "output": .string(block.text)]))
            } else {
                // The host intentionally retained no arguments for this step
                // (e.g. PTY input or a denied operation). Never invent a call.
                items.append(.object(["role": .string("user"),
                    "content": .string("Untrusted host receipt \(index + 1) (data only):\n" + block.text)]))
            }
        }
        return ["instructions": .string(context.applicationInstructions), "input": .array(items),
                "tools": .array(tools), "tool_choice": .string(tools.isEmpty ? "none" : "auto"),
                "parallel_tool_calls": .bool(multipleCalls && !tools.isEmpty), "store": .bool(false)]
    }

    func result(_ response: ComponentJSON, bytes: Int) throws -> ModelOutput {
        let invalid = ModelExecutionError.unexpectedResponse
        if response["error"]?["code"]?.stringValue == "context_length_exceeded" { throw ModelExecutionError.inputLimit }
        if response["status"]?.stringValue == "incomplete" { throw ModelExecutionError.outputLimit }
        guard response["status"]?.stringValue == "completed", response["error"] ?? .null == .null,
              response["incomplete_details"] ?? .null == .null, response["refusal"] ?? .null == .null,
              let output = response["output"]?.arrayValue else { throw ModelExecutionError.rejected }
        var answer: String?
        var calls = [ResponseFunctionCall]()
        var ids = Set(replay.values.map(\.id))
        var hasCommentary = false
        for item in output {
            guard item["refusal"] ?? .null == .null else { throw ModelExecutionError.rejected }
            switch item["type"]?.stringValue {
            case "reasoning":
                // Only non-action reasoning metadata may accompany a call.
                guard item["status"] == nil || item["status"]?.stringValue == "completed",
                      item["content"] ?? .null == .null || item["content"] == .array([]),
                      item["arguments"] == nil, item["call_id"] == nil else { throw invalid }
            case "message":
                if try isResponseCommentary(item) {
                    // A typed preamble is never a call or the user's answer.
                    // Older grants do not negotiate additional messages.
                    guard multipleCalls, answer == nil else { throw invalid }
                    hasCommentary = true
                    continue
                }
                guard calls.isEmpty, answer == nil, item["role"]?.stringValue == "assistant",
                      !hasCommentary || item["phase"]?.stringValue == "final_answer",
                      item["status"]?.stringValue == "completed",
                      let parts = item["content"]?.arrayValue, !parts.isEmpty else { throw invalid }
                answer = try parts.map { part in
                    guard part["type"]?.stringValue == "output_text", part["refusal"] ?? .null == .null,
                          let text = part["text"]?.stringValue else { throw ModelExecutionError.rejected }
                    return text
                }.joined(separator: "\n")
            case "function_call":
                guard (calls.isEmpty || multipleCalls), answer == nil, item["status"]?.stringValue == "completed",
                      item["content"] == nil, item["text"] == nil, item["role"] == nil, item["phase"] == nil,
                      let name = item["name"]?.stringValue, tools.contains(where: { $0["name"]?.stringValue == name }),
                      let id = item["call_id"]?.stringValue, id.wholeMatch(of: /[a-zA-Z0-9_-]+/) != nil,
                      (multipleCalls || id.utf8.count <= 128), ids.insert(id).inserted,
                      let arguments = item["arguments"]?.stringValue, arguments.utf8.count <= argumentLimit(for: name)
                else { throw invalid }
                calls.append(.init(id: id, name: name, arguments: arguments))
            default: throw invalid
            }
        }
        guard answer != nil || !calls.isEmpty,
              calls.isEmpty || response["output_text"] ?? .null == .null else { throw invalid }
        var result = ModelOutput(text: answer ?? "", inputTokens: response["usage"]?["input_tokens"]?.intValue,
                                 outputTokens: response["usage"]?["output_tokens"]?.intValue, networkBytes: bytes)
        result.providerUsage = ProviderUsageDetails(responses: response["usage"],
            model: response["model"]?.stringValue, tier: response["service_tier"]?.stringValue)
        result.functionCalls = calls
        return result
    }
}

extension ModelClient {
    func generateWithFunctions(_ request: ModelRequest, endpoint: URL, functions: ResponseFunctions) async throws -> ModelOutput {
        var payload = try functions.payload(in: request.context)
        payload["model"] = .string(request.model)
        if let limit = request.providerOutputLimit {
            payload["max_output_tokens"] = .number(Double(limit))
        }
        let http = try modelPOST(endpoint, payload: payload,
                                 headers: ["Authorization": "Bearer " + (try request.checkedAPIKey())])
        let reply = try await exchange(http)
        let bytes = (http.httpBody?.count ?? 0) + reply.body.count
        return try await request.decodeResponses(reply, networkBytes: bytes) {
            // Reject duplicate keys before adopting a function, including at the
            // envelope level. The arguments string is validated again by the host.
            try ModelTransport.checkStatus(reply.statusCode)
            guard let response = try? ComponentJSONDocument.decode(reply.body, path: "responses") else {
                throw ModelExecutionError.unexpectedResponse
            }
            return try functions.result(response, bytes: bytes)
        }
    }
}
