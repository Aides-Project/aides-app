import AidesCore
import Foundation

/// Optional scalar fields from the provider's usage envelope only. Never
/// retain the envelope, provider labels, generated text or pricing hints.
package struct ProviderUsageDetails: Codable, Sendable {
    private static let currencies = Set(Locale.commonISOCurrencyCodes)
    package let cacheRead: Int?
    package let cacheWrite: Int?
    package let charge: Charge?

    package struct Charge: Codable, Sendable {
        package let amount: Decimal
        package let currency: String
        package let estimated: Bool

        init(estimate: Decimal) {
            amount = estimate
            currency = "USD"
            estimated = true
        }

        // Some transports include a billed amount with explicit currency.
        // Unqualified numbers (including zero) have no known monetary unit.
        fileprivate init?(_ usage: ComponentJSON) {
            guard let cost = usage["cost"],
                  case let .number(value) = cost["amount"] ?? cost, value.isFinite, value >= 0,
                  let amount = Decimal(string: String(value), locale: Locale(identifier: "en_US_POSIX")),
                  !amount.isNaN, amount >= 0, (value == 0 || amount > 0),
                  let currency = (cost["currency"] ?? usage["currency"])?.stringValue,
                  usage["currency"] == nil || usage["currency"]?.stringValue == currency,
                  ProviderUsageDetails.currencies.contains(currency) else { return nil }
            self.amount = amount
            self.currency = currency
            self.estimated = false
        }
    }

    package init?(responses usage: ComponentJSON?, model: String? = nil, tier: String? = nil) {
        guard let usage else { return nil }
        let details = usage["input_tokens_details"] ?? usage["prompt_tokens_details"]
        let charge = usage["cost"] == nil
            ? AstraTokenRate.estimate(usage: usage, model: model, tier: tier)
            : Charge(usage)
        self.init(input: usage["input_tokens"]?.intValue ?? usage["prompt_tokens"]?.intValue,
                  read: details?["cached_tokens"]?.intValue ?? usage["prompt_cache_hit_tokens"]?.intValue,
                  write: details?["cache_write_tokens"]?.intValue, charge: charge)
    }

    init?(usage decoder: Decoder) {
        self.init(responses: try? ComponentJSON(from: decoder))
    }

    init?(input: Int?, read: Int?, write: Int?, charge: Charge?) {
        if let input, input >= 0, (read ?? 0) >= 0, (write ?? 0) >= 0,
           (read ?? 0) <= input, (write ?? 0) <= input - (read ?? 0) {
            cacheRead = read
            cacheWrite = write
        } else {
            cacheRead = nil
            cacheWrite = nil
        }
        self.charge = charge
        if cacheRead == nil && cacheWrite == nil && charge == nil { return nil }
    }

    package func checked(input: Int?, allowCharge: Bool, allowAstraEstimate: Bool = false) -> Self? {
        let verified = charge.flatMap { value in
            allowCharge && (!value.estimated || (allowAstraEstimate && value.currency == "USD")) &&
                !value.amount.isNaN && value.amount >= 0 &&
                Self.currencies.contains(value.currency) ? value : nil
        }
        return Self(input: input, read: cacheRead, write: cacheWrite, charge: verified)
    }
}
