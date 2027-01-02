import AidesCore
@testable import AidesExecution
import Foundation
import Synchronization
import Testing

struct SubscriptionEventBoundsTests {
    private func request() -> ModelRequest {
        let context = ModelContext(applicationInstructions: "Reply.",
                                   currentMessage: .init(role: .user, text: "Sample."))
        var frame = ModelRequest(provider: .chatGPT, endpoint: URL(string: "https://api.openai.com/v1")!,
            model: "fixture", apiKey: "fixture", context: context, cloudMethod: .chatGPTSubscription)
        frame.generationBudget = .subscriptionEvents
        return frame
    }

    @Test func manySmallEventsCanOutliveTheFormerWireLimit() async throws {
        let checks = Mutex(0)
        let message = String(repeating: "x", count: 48)
        let delta = Data(#"data: {"type":"response.output_text.delta","delta":"\#(message)","padding":"\#(String(repeating: "p", count: 8192))"}"#.utf8)
        let count = 1 + ModelTransport.maximumResponseBytes / delta.count
        let expected = String(repeating: message, count: count)
        let last = Data(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"\#(expected)"}]}],"usage":{"input_tokens":47,"output_tokens":22}}}"#.utf8)
        let wireBytes = (delta.count + 1) * count + last.count
        #expect(wireBytes > ModelTransport.maximumResponseBytes)
        #expect(throws: ModelExecutionError.outputLimit) {
            try ModelTransport.LineBuffer(perEvent: false, expected: Int64(wireBytes))
        }
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unexpectedResponse },
            exchangeLines: { _, _ in throw ModelExecutionError.outputLimit }, localGenerate: nil,
            exchangeResponseEvents: { _, receive in
                #expect(checks.withLock { $0 } == 1)
                var buffer = try ModelTransport.LineBuffer(perEvent: true, expected: Int64(wireBytes))
                for _ in 0..<count {
                    for byte in delta { _ = try buffer.append(byte) }
                    let line = try buffer.append(10)
                    try await receive(#require(line))
                }
                for byte in last { _ = try buffer.append(byte) }
                try await receive(buffer.pending)
                #expect(buffer.count == wireBytes)
                return buffer.count
            }).checkingDispatch { checks.withLock { $0 += 1 } }
        var current = request()
        current.requiresSingleDecision = true
        let result = try await client.generate(current)
        #expect(result.text == expected && result.networkBytes > wireBytes)
        #expect(result.inputTokens == 47 && result.outputTokens == 22)
        var old = current
        old.generationBudget = .fixed
        let previous = old
        await #expect(throws: ModelExecutionError.outputLimit) { try await client.generate(previous) }
        #expect(checks.withLock { $0 } == 2)
    }

    @Test func anUnterminatedEventStillHasABufferBound() throws {
        var buffer = try ModelTransport.LineBuffer(perEvent: true, expected: -1)
        for _ in 0..<ModelTransport.maximumResponseBytes { _ = try buffer.append(65) }
        #expect(throws: ModelExecutionError.outputLimit) { try buffer.append(66) }
        #expect(buffer.pending.count == ModelTransport.maximumResponseBytes)
    }

    @Test func accumulatedOutputRemainsBoundedAndNeedsACompleteResponse() async throws {
        for overflow in [true, false] {
            let chunk = String(repeating: "x", count: ModelTransport.maximumResponseBytes / 4)
            let delta = Data(#"data: {"type":"response.output_text.delta","delta":"\#(chunk)"}"#.utf8)
            let client = ModelClient(exchange: { _ in throw ModelExecutionError.unexpectedResponse },
                exchangeLines: { _, receive in
                    let count = overflow ? 5 : 4
                    for _ in 0..<count { try await receive(delta) }
                    return count * delta.count
                })
            let reason: ModelExecutionError = overflow ? .outputLimit : .unavailable
            await #expect(throws: reason) { try await client.generate(request()) }
        }
    }

    @Test func switchingBuffersDoesNotBypassDispatchOrChangeOtherRoutes() async throws {
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unexpectedResponse },
            exchangeLines: { _, _ in throw ModelExecutionError.unexpectedResponse },
            localGenerate: nil, exchangeResponseEvents: { _, _ in throw ModelExecutionError.unexpectedResponse })
            .checkingDispatch { throw ModelExecutionError.rejected }
        await #expect(throws: ModelExecutionError.rejected) { try await client.generate(request()) }
        var api = ModelRequest(provider: .openAI, endpoint: URL(string: "https://api.openai.com/v1")!,
                               model: "fixture", apiKey: "fixture", context: request().context, cloudMethod: .openAIKey)
        api.generationBudget = .subscriptionEvents
        #expect(throws: ModelExecutionError.invalidConfiguration) { try api.validate() }
    }
}
