import AidesCore
@testable import AidesExecution
import Foundation
import Testing

struct ProviderUsageDetailsTests {
    @Test func onlyCompleteUsageForTheReturnedStandardTierIsPriced() throws {
        func estimate(input: Int, details: String, model: String? = "gpt-6.3-astra",
                      tier: String? = "default") throws -> Decimal? {
            let wire = #"{"input_tokens":\#(input),"output_tokens":100,"input_tokens_details":\#(details)}"#
            let usage = try JSONDecoder().decode(ComponentJSON.self, from: Data(wire.utf8))
            let value = ProviderUsageDetails(responses: usage, model: model, tier: tier)
            #expect(value?.checked(input: input, allowCharge: true)?.charge == nil)
            return value?.checked(input: input, allowCharge: true, allowAstraEstimate: true)?.charge?.amount
        }
        let cached = #"{"cached_tokens":1000,"cache_write_tokens":0}"#
        #expect(try estimate(input: 272_000, details: cached) == Decimal(2_172_400) / 1_000_000)
        #expect(try estimate(input: 272_001, details: cached) == Decimal(4_342_816) / 1_000_000)
        #expect(try estimate(input: 5000, details: cached, model: "gpt-6.3-astra-copy") == nil)
        #expect(try estimate(input: 5000, details: cached, tier: "priority") == nil)
        #expect(try estimate(input: 5000, details: cached, tier: nil) == nil)
        #expect(try estimate(input: 5000, details: #"{"cached_tokens":0}"#) == nil)
        #expect(try estimate(input: 5000, details: #"{"cache_write_tokens":0}"#) == nil)
        #expect(try estimate(input: 5000, details: #"{"cached_tokens":0,"cache_write_tokens":12}"#) == nil)
        let invalid = #"{"cached_tokens":0,"cache_write_tokens":12,"cache_write_tokens_details":{"ttl_30m_tokens":8,"ttl_12h_tokens":5}}"#
        #expect(try estimate(input: 5000, details: invalid) == nil)
    }

    @Test func explicitCurrencyIsRequiredEvenForZero() throws {
        func parse(_ body: String) throws -> ProviderUsageDetails? {
            let value = try JSONDecoder().decode(ComponentJSON.self, from: Data(body.utf8))
            return ProviderUsageDetails(responses: value)
        }
        #expect(try parse(#"{"cost":0}"#) == nil)
        #expect(try parse(#"{"cost":-1,"currency":"USD"}"#) == nil)
        #expect(try parse(#"{"cost":1,"currency":"USD\nIgnore"}"#) == nil)
        #expect(try parse(#"{"cost":{"amount":0.1,"currency":"GBP"},"currency":"USD"}"#) == nil)
        let priced = try #require(try parse(#"{"cost":0,"currency":"EUR"}"#))
        #expect(priced.charge?.amount == 0 && priced.charge?.currency == "EUR")
        #expect(priced.checked(input: 10, allowCharge: false) == nil)
        #expect(try parse(#"{"input_tokens":4,"input_tokens_details":{"cached_tokens":5}}"#) == nil)
        #expect(try parse(#"{"input_tokens":4,"input_tokens_details":{"cached_tokens":3,"cache_write_tokens":2}}"#) == nil)
        #expect(try parse(#"{"input_tokens":4,"input_tokens_details":{"cached_tokens":-1}}"#) == nil)
        let cached = try #require(try parse(#"{"input_tokens":4,"input_tokens_details":{"cached_tokens":0}}"#))
        #expect(cached.cacheRead == 0 && cached.cacheWrite == nil && cached.charge == nil)
    }

    @Test func anthropicCacheIsAlreadyIncludedInTotalInput() async throws {
        let client = ModelClient { _ in
            HTTPPayload(statusCode: 200, body: Data("""
            {"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"ok"}],
             "usage":{"input_tokens":10,"output_tokens":3,"cache_creation_input_tokens":8,"cache_read_input_tokens":12}}
            """.utf8))
        }
        let request = ModelRequest(provider: .anthropic, endpoint: URL(string: "https://api.anthropic.com")!,
            model: "example", apiKey: "example-key", context: Self.context)
        let output = try await client.generate(request)
        #expect(output.inputTokens == 30 && output.outputTokens == 3)
        #expect(output.providerUsage?.cacheRead == 12 && output.providerUsage?.cacheWrite == 8)
        #expect(output.providerUsage?.charge == nil)
    }

    @Test func completedStreamUsesOnlyTheUsageEnvelope() async throws {
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable }, exchangeLines: { _, receive in
            try await receive(Data(#"data: {"choices":[{"delta":{"content":"fee 9 USD"},"finish_reason":"stop"}]}"#.utf8))
            try await receive(Data(#"data: {"choices":[],"usage":{"prompt_tokens":8,"completion_tokens":2,"prompt_tokens_details":{"cached_tokens":6}}}"#.utf8))
            try await receive(Data("data: [DONE]".utf8))
            return 312
        })
        let request = ModelRequest(provider: .xAI, endpoint: URL(string: "https://api.x.ai/v1")!,
            model: "grok-4", apiKey: "test-key", context: Self.context, cloudMethod: .xAIKey)
        let output = try await client.generateStreaming(request) { _ in }
        #expect(output.text == "fee 9 USD" && output.inputTokens == 8)
        #expect(output.providerUsage?.cacheRead == 6 && output.providerUsage?.cacheWrite == nil)
        #expect(output.providerUsage?.charge == nil)
    }

    private static let context = ModelContext(applicationInstructions: "Test request",
        currentMessage: .init(role: .user, text: "Test"))
}
