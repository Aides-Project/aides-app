import AidesCore
import Foundation

/// A terminal provider receipt is independent of a usable answer. Never
/// settle from a delta, a duplicate key, a partial count or the model's text.
struct ResponseUsageReceipt: Sendable {
    private let input: Int
    private let output: Int
    let details: ProviderUsageDetails?

    init?(anthropic bytes: Data) {
        let keys: Set<String> = ["input_tokens", "output_tokens", "cache_read_input_tokens",
                                 "cache_creation_input_tokens"]
        guard let response = try? ComponentJSONDocument.decode(
                bytes, path: "message receipt", unsignedNumberKeys: keys),
              response["error"] ?? .null == .null, response["role"]?.stringValue == "assistant",
              let reason = response["stop_reason"]?.stringValue,
              ["max_tokens", "model_context_window_exceeded", "end_turn", "stop_sequence", "refusal",
               "tool_use", "pause_turn"].contains(reason),
              let usage = response["usage"], let raw = usage["input_tokens"]?.intValue,
              let output = usage["output_tokens"]?.intValue, raw >= 0, output >= 0 else { return nil }
        // Messages reports new, cached and written inputs separately. Never
        // substitute a partial total when one of these counters is malformed.
        var input = raw
        for name in ["cache_read_input_tokens", "cache_creation_input_tokens"] {
            guard let field = usage[name], field != .null else { continue }
            guard let n = field.intValue, n >= 0, n <= Int.max - input else { return nil }
            input += n
        }
        guard output <= Int.max - input else { return nil }
        self.input = input
        self.output = output
        details = ProviderUsageDetails(input: input, read: usage["cache_read_input_tokens"]?.intValue,
            write: usage["cache_creation_input_tokens"]?.intValue,
            charge: ProviderUsageDetails(responses: usage)?.charge)
    }

    static func chatTerminal(_ response: ComponentJSON) -> Bool {
        guard let choices = response["choices"]?.arrayValue, choices.count == 1,
              let reason = choices[0]["finish_reason"]?.stringValue else { return false }
        return ["stop", "length", "content_filter", "refusal", "tool_calls", "function_call"].contains(reason)
    }

    init?(chat bytes: Data, trailer: Bool = false) {
        let counts: Set<String> = ["prompt_tokens", "completion_tokens"]
        let all = counts.union(["cached_tokens", "cache_write_tokens", "prompt_cache_hit_tokens"])
        let complete = try? ComponentJSONDocument.decode(bytes, path: "chat receipt", unsignedNumberKeys: all)
        guard let response = complete ?? (try? ComponentJSONDocument.decode(
                bytes, path: "chat counts", unsignedNumberKeys: counts)),
              response["error"] ?? .null == .null,
              response["base_resp"] ?? .null == .null || response["base_resp"]?["status_code"]?.intValue == 0,
              trailer ? response["choices"] == .array([]) : Self.chatTerminal(response),
              let usage = response["usage"], let input = usage["prompt_tokens"]?.intValue,
              let output = usage["completion_tokens"]?.intValue,
              input >= 0, output >= 0, input <= Int.max - output else { return nil }
        self.input = input
        self.output = output
        details = complete == nil ? nil : ProviderUsageDetails(responses: usage)
    }

    init?(_ bytes: Data, event: Bool = false) {
        let counters: Set<String> = ["input_tokens", "output_tokens"]
        let cache: Set<String> = ["cached_tokens", "cache_write_tokens", "prompt_cache_hit_tokens",
                                  "ttl_30m_tokens", "ttl_12h_tokens"]
        let complete = try? ComponentJSONDocument.decode(
            bytes, path: "response receipt", unsignedNumberKeys: counters.union(cache))
        // Invalid optional cache metadata cannot erase a valid token receipt.
        guard let object = complete ?? (try? ComponentJSONDocument.decode(
            bytes, path: "response counts", unsignedNumberKeys: counters)) else { return nil }
        let response: ComponentJSON
        if event {
            guard let type = object["type"]?.stringValue,
                  ["response.completed", "response.incomplete", "response.failed"].contains(type),
                  let body = object["response"] else { return nil }
            response = body
        } else {
            response = object
        }
        guard let status = response["status"]?.stringValue, ["completed", "incomplete", "failed"].contains(status),
              let usage = response["usage"], let input = usage["input_tokens"]?.intValue,
              let output = usage["output_tokens"]?.intValue,
              input >= 0, output >= 0, input <= Int.max - output else { return nil }
        self.input = input
        self.output = output
        details = complete == nil ? nil : ProviderUsageDetails(
            responses: usage, model: event ? nil : response["model"]?.stringValue,
            tier: event ? nil : response["service_tier"]?.stringValue)
    }

    func receipt(networkBytes: Int) -> ModelOutput {
        var result = ModelOutput(text: "", inputTokens: input, outputTokens: output, networkBytes: networkBytes)
        result.providerUsage = details
        return result
    }
}

extension ModelRequest {
    func decodeResponses(_ payload: HTTPPayload, networkBytes: Int,
                         _ decode: () throws -> ModelOutput) async throws -> ModelOutput {
        do {
            try Task.checkCancellation()
            var result = try decode()
            if result.inputTokens != nil || result.outputTokens != nil || result.providerUsage != nil {
                result.providerUsage = ResponseUsageReceipt(payload.body)?.details
            }
            return result
        } catch {
            if payload.statusCode == 200, let recordRejectedUsage,
               let usage = ResponseUsageReceipt(payload.body) {
                try await recordRejectedUsage(usage.receipt(networkBytes: networkBytes))
            }
            throw error
        }
    }
}
