#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// The real OpenAI request is already encoded and authorization has run
/// before this transport sees it. Never serialize or diagnose the request
/// object itself. Only validated, original body bytes leave this fixture.
enum SubagentAPI {
    static let model = "gpt-6.3-astra"
    private static let synthetic = "offline-subagent-placeholder"
    enum Failure: Error { case invalidFixture, unexpectedWire, invalidResponse }

    static func service(_ host: AidesServer.Host) async throws -> AidesService {
        let blocked = ModelClient(exchange: { _ in throw Failure.unexpectedWire },
                                  exchangeLines: { _, _ in throw Failure.unexpectedWire })
        return try await AidesService(host: host, jobClient: blocked, cloudCatalog: { method, value in
            guard method == .openAIKey, value == synthetic else { throw Failure.invalidFixture }
            return [.init(id: model, name: "Offline Responses fixture")]
        })
    }

    static func connection(_ fixture: RealComponentFixture) async throws -> UUID {
        let saved = try await fixture.service.saveCloudKey(.init(apiKey: synthetic, replace: false),
                                                           method: .openAIKey, deviceID: fixture.owner)
        guard let result = saved.cloudConnections?.first(where: { $0.method == .openAIKey }) else {
            throw Failure.invalidFixture
        }
        return result.id
    }

    static func body(_ request: URLRequest) throws -> Data {
        guard request.httpMethod == "POST", request.url?.absoluteString == "https://api.openai.com/v1/responses",
              let bytes = request.httpBody, bytes.range(of: Data(synthetic.utf8)) == nil,
              let fields = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              Set(fields.keys).subtracting(["max_output_tokens"]) == ["model", "instructions", "input", "store"],
              fields["model"] as? String == model, fields["store"] as? Bool == false,
              fields["max_output_tokens"] == nil ||
                  (16...131_072).contains(fields["max_output_tokens"] as? Int ?? 0),
              let rules = fields["instructions"] as? String, !rules.isEmpty,
              let inputs = fields["input"] as? [[String: Any]], inputs.count == 1, let input = inputs.first,
              Set(input.keys) == ["role", "content"], input["role"] as? String == "user" else {
            throw Failure.unexpectedWire
        }
        if let value = input["content"] as? String {
            guard !value.isEmpty else { throw Failure.unexpectedWire }
        } else {
            guard let blocks = input["content"] as? [[String: String]], !blocks.isEmpty,
                  blocks.allSatisfy({ Set($0.keys) == ["type", "text"] && $0["type"] == "input_text" &&
                      $0["text"]?.isEmpty == false }) else { throw Failure.unexpectedWire }
        }
        return bytes
    }

    /// Project only transport status and counts. No free-form failure
    /// description, response identifiers or reasoning text in diagnostics.
    struct Receipt: Decodable {
        struct Incomplete: Decodable { let reason: String? }
        struct Usage: Decodable {
            struct Details: Decodable { let reasoning_tokens: Int? }
            let input_tokens: Int?
            let output_tokens: Int?
            let output_tokens_details: Details?
        }
        let status: String
        let incomplete_details: Incomplete?
        let usage: Usage?
        var providerStatus: String {
            ["completed", "incomplete", "failed", "in_progress", "cancelled", "queued"].contains(status)
                ? status : "unknown"
        }
        var incompleteReason: String? {
            incomplete_details?.reason.map { ["max_output_tokens", "content_filter"].contains($0) ? $0 : "unknown" }
        }
    }

    enum Reply: Sendable {
        case text(String)
        case json(Data)

        var bytes: Data {
            switch self {
            case .text(let text): Data(text.utf8)
            case .json(let bytes): bytes
            }
        }

        func payload() throws -> HTTPPayload {
            let body: Data
            switch self {
            case .json(let bytes): body = bytes
            case .text(let text):
                // Deliberately omit usage. Only an actual response envelope
                // can provide measured token counts.
                let response: [String: Any] = ["status": "completed", "output": [
                    ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
                ]]
                body = try JSONSerialization.data(withJSONObject: response)
            }
            guard body.count <= ModelTransport.maximumResponseBytes else { throw ModelExecutionError.outputLimit }
            return HTTPPayload(statusCode: 200, body: body)
        }
    }
}
#endif
