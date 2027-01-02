import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct CompatibleRejectedUsageTests {
    private actor Ledger {
        private(set) var entries: [ModelOutput] = []
        func record(_ output: ModelOutput) { entries.append(output) }
    }

    private func request(_ ledger: Ledger, messages: Bool = false) -> ModelRequest {
        let method: CloudConnectionMethod = messages ? .anthropicKey : .xAIKey
        let context = ModelContext(applicationInstructions: "Decide.",
                                   currentMessage: .init(role: .user, text: "Synthetic question."))
        var result = ModelRequest(provider: method.executionProvider, endpoint: URL(string: method.endpoint)!,
            model: messages ? "claude-sonnet-4-6" : "grok-4", apiKey: "test-key", context: context,
            cloudMethod: method, requiresCompleteOutput: true)
        result.rejectsProviderRefusal = true
        result.recordRejectedUsage = { await ledger.record($0) }
        return result
    }

    private static let chatUsage = #"{"prompt_tokens":127,"completion_tokens":19,"prompt_tokens_details":{"cached_tokens":9},"cost":{"amount":0.125,"currency":"USD"}}"#
    private static let messageUsage = #"{"input_tokens":113,"output_tokens":19,"cache_read_input_tokens":9,"cache_creation_input_tokens":5}"#

    private func post(_ body: String, status: Int = 200) -> ModelClient {
        ModelClient(exchange: { _ in HTTPPayload(statusCode: status, body: Data(body.utf8)) })
    }

    private func stream(_ frames: [String]) -> ModelClient {
        ModelClient(exchange: { _ in throw ModelExecutionError.unavailable }, exchangeLines: { _, receive in
            var bytes = 0
            for frame in frames {
                let line = Data(("data: " + frame).utf8)
                try await receive(line)
                bytes += line.count
            }
            return bytes
        })
    }

    private func verify(_ ledger: Ledger, messages: Bool = false) async throws {
        let entries = await ledger.entries
        try #require(entries.count == 1)
        let record = entries[0]
        #expect(record.text.isEmpty && record.functionCalls.isEmpty)
        #expect(record.inputTokens == 127 && record.outputTokens == 19 && record.networkBytes > 0)
        #expect(record.providerUsage?.cacheRead == 9)
        if messages {
            #expect(record.providerUsage?.cacheWrite == 5)
            #expect(record.providerUsage?.charge == nil)
        } else {
            #expect(record.providerUsage?.charge?.currency == "USD")
            #expect(record.providerUsage?.charge?.amount == Decimal(125) / 1_000)
        }
    }

    @Test(arguments: [true, false])
    func rejectedMessagesKeepTheirTerminalUsageOnly(_ messages: Bool) async throws {
        let usage = messages ? Self.messageUsage : Self.chatUsage
        func response(_ reason: String) -> String {
            if messages {
                return #"{"role":"assistant","content":[{"type":"text","text":"partial"}],"stop_reason":"\#(reason)","usage":\#(usage)}"#
            }
            return #"{"choices":[{"message":{"role":"assistant","content":"partial"},"finish_reason":"\#(reason)"}],"usage":\#(usage)}"#
        }
        let truncated = response(messages ? "max_tokens" : "length")
        for (body, error) in [(truncated, ModelExecutionError.outputLimit),
                              (response(messages ? "refusal" : "content_filter"), .rejected)] {
            let ledger = Ledger()
            await #expect(throws: error) {
                try await post(body).generate(request(ledger, messages: messages))
            }
            try await verify(ledger, messages: messages)
        }
        let counter = messages ? "cache_read_input_tokens" : "completion_tokens"
        let tokens = messages ? "9" : "19"
        let original = #""\#(counter)":\#(tokens)"#
        let noBill = [
            truncated.replacing(usage, with: "null"),
            truncated.replacing(original, with: original + "," + original),
            truncated.replacing(original, with: original + ".00000000000000001"),
            truncated.replacing(original, with: #""\#(counter)":-1"#),
            truncated.replacing(original, with: #""other":\#(tokens)"#).replacing("output_tokens", with: "none")
        ]
        let ledger = Ledger()
        for body in noBill {
            await #expect(throws: (any Error).self) {
                try await post(body).generate(request(ledger, messages: messages))
            }
        }
        await #expect(throws: ModelExecutionError.rateLimited) {
            try await post(truncated, status: 429).generate(request(ledger, messages: messages))
        }
        let completed = try await post(response(messages ? "end_turn" : "stop"))
            .generate(request(ledger, messages: messages))
        #expect(completed.inputTokens == 127 && completed.outputTokens == 19)
        #expect(await ledger.entries.isEmpty)
    }

    @Test func streamRequiresAProofOfCompletionBeforeAdoptingUsage() async throws {
        let terminal = #"{"id":"a","choices":[{"delta":{},"finish_reason":"length"}]}"#
        let trailer = #"{"id":"a","choices":[],"usage":\#(Self.chatUsage)}"#
        let combined = #"{"choices":[{"delta":{},"finish_reason":"length"}],"usage":\#(Self.chatUsage)}"#
        let refused = #"{"choices":[{"delta":{"refusal":"declined"}}]}"#
        let later = #"{"choices":[{"delta":{"content":"do not display"}}]}"#
        for frames in [[terminal, trailer], [combined], [refused, later, terminal, trailer]] {
            let ledger = Ledger()
            let reason = frames.first == refused ? ModelExecutionError.rejected : .outputLimit
            await #expect(throws: reason) {
                try await stream(frames + ["[DONE]"]).generateStreaming(request(ledger)) { _ in
                    Issue.record("A refused stream cannot resume sending text.")
                }
            }
            try await verify(ledger)
        }
        for frames in [[trailer], [trailer, terminal], [terminal], [terminal, trailer, trailer],
                       [terminal, "[DONE]", trailer], [terminal, trailer.replacing(#""a""#, with: #""b""#)],
                       [terminal, trailer.replacing("prompt_tokens", with: "missing")]] {
            let ledger = Ledger()
            await #expect(throws: (any Error).self) {
                try await stream(frames).generateStreaming(request(ledger)) { _ in }
            }
            #expect(await ledger.entries.isEmpty)
        }
    }

    @Test func onlyProviderDefaultStreamsIgnoreDiscardedEnvelopeBytes() async throws {
        let ledger = Ledger()
        let fixed = request(ledger)
        var updated = fixed
        updated.generationBudget = .providerDefault
        let current = updated
        let padding = String(repeating: "g", count: 8192)
        let line = Data(#"data: {"choices":[{"delta":{"content":"o","reasoning_content":"\#(padding)"}}]}"#.utf8)
        let lines = 1 + ModelTransport.maximumResponseBytes / line.count
        let tail = Data(#"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":\#(Self.chatUsage)}"#.utf8)
        let wire = lines * line.count + tail.count
        #expect(wire > ModelTransport.maximumResponseBytes)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.invalidConfiguration },
            exchangeLines: { _, _ in throw ModelExecutionError.outputLimit }, localGenerate: nil,
            exchangeResponseEvents: { _, receive in
                for _ in 0..<lines { try await receive(line) }
                try await receive(tail)
                return wire
            })
        await #expect(throws: ModelExecutionError.outputLimit) { try await client.generateStreaming(fixed) { _ in } }
        let result = try await client.generateStreaming(current) { _ in }
        #expect(result.text == String(repeating: "o", count: lines))
        #expect(result.inputTokens == 127 && result.outputTokens == 19 && result.networkBytes > wire)
        #expect(await ledger.entries.isEmpty)

        let chunk = String(repeating: "v", count: ModelTransport.maximumResponseBytes / 4)
        let visible = #"{"choices":[{"delta":{"content":"\#(chunk)"}}]}"#
        let complete = #"{"choices":[{"delta":{},"finish_reason":"stop"}],"usage":\#(Self.chatUsage)}"#
        let tooMuch = stream(Array(repeating: visible, count: 5) + [complete])
        await #expect(throws: ModelExecutionError.outputLimit) {
            try await tooMuch.generateStreaming(current) { _ in }
        }
        try await verify(ledger)
    }
}
