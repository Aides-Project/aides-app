import AidesCore
import Foundation

/// Snapshot on 2027-01-02. USD tenths per million text tokens. A price
/// change applies to new receipts only. Persist the resulting estimate.
/// https://developers.openai.com/api/docs/models/gpt-6.3-astra
/// https://developers.openai.com/api/docs/guides/prompt-caching
/// https://developers.openai.com/api/reference/resources/responses/methods/create
package enum AstraTokenRate {
    package static let model = "gpt-6.3-astra"

    private struct Rate {
        let input, read, write30m, write12h, output: Int
    }

    private static let standard = Rate(input: 80, read: 4, write30m: 100, write12h: 200, output: 400)
    private static let long = Rate(input: 160, read: 8, write30m: 200, write12h: 400, output: 600)

    /// This describes the response, not the requested target. The server
    /// separately checks the immutable request's exact model and API route.
    static func estimate(usage: ComponentJSON, model: String?, tier: String?) -> ProviderUsageDetails.Charge? {
        guard model == self.model, tier == "default",
              let input = usage["input_tokens"]?.intValue, (1...922_000).contains(input),
              let output = usage["output_tokens"]?.intValue, (0...128_000).contains(output),
              let details = usage["input_tokens_details"],
              let read = details["cached_tokens"]?.intValue, (0...input).contains(read),
              let writes = details["cache_write_tokens"]?.intValue, (0...(input - read)).contains(writes)
        else { return nil }

        let shortWrites: Int, longWrites: Int
        if let breakdown = details["cache_write_tokens_details"] {
            guard let short = breakdown["ttl_30m_tokens"]?.intValue, (0...writes).contains(short),
                  let long = breakdown["ttl_12h_tokens"]?.intValue, long == writes - short else { return nil }
            shortWrites = short
            longWrites = long
        } else {
            guard writes == 0 else { return nil }
            shortWrites = 0
            longWrites = 0
        }

        // Long pricing applies to the entire frame, including cached input.
        // The three input categories are disjoint. Output already includes reasoning.
        let price = input > 272_000 ? long : standard
        let ordinary = input - read - writes
        let total = ordinary * price.input + read * price.read + shortWrites * price.write30m
            + longWrites * price.write12h + output * price.output
        return .init(estimate: Decimal(total) / 10_000_000)
    }
}
