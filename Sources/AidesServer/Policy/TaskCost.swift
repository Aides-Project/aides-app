import AidesCore
import AidesExecution
import Foundation

extension ServerState {
    /// Never infer the original connection from a mutable catalog entry.
    func taskUsage(_ usage: ProviderUsageDetails, for row: ModelCallRecord) -> ProviderUsageDetails? {
        let basis = context.requests[row.taskID]?.basis
        let api = basis.map {
            $0.target.id == row.modelID && $0.target.provider.needsAPIKey &&
                $0.method != .qwenTokenPlan && $0.method != .miniMaxMPlan
        } ?? false
        let direct = basis.map { $0.target.acceptsAstraRate(method: $0.method) } ?? false
        return usage.checked(input: row.inputTokens, allowCharge: api, allowAstraEstimate: direct)
    }

    /// Only this task's dispatched calls, including earlier attempts and
    /// children. A reservation without a receipt makes the total unknown.
    func taskCost(for task: UUID) -> String? {
        var calls = 0, charged = 0, estimated = 0
        var read = CacheCount(), written = CacheCount()
        var amount = Decimal.zero, currency: String?
        var comparable = true
        for row in context.calls.values where row.taskID == task && row.dispatchedAt != nil {
            calls += 1
            guard row.receivedAt != nil, let details = row.providerUsage,
                  let usage = taskUsage(details, for: row) else { continue }
            read.add(usage.cacheRead)
            written.add(usage.cacheWrite)
            guard let charge = usage.charge else { continue }
            if currency == nil { currency = charge.currency }
            var previous = amount, value = charge.amount
            if charge.currency != currency || NSDecimalAdd(&amount, &previous, &value, .plain) != .noError {
                comparable = false
            }
            charged += 1
            if charge.estimated { estimated += 1 }
        }
        guard charged > 0 || read.known > 0 || written.known > 0 else { return nil }
        var cost = "unknown"
        if comparable, let currency {
            let source = estimated == 0 ? "provider reported" : estimated == charged
                ? "OpenAI Standard token estimate" : "provider reported + OpenAI Standard token estimate"
            let subtotal = "\(currency) \(amount) (\(source))"
            cost = charged == calls ? subtotal : "unknown, subtotal \(subtotal) \(charged)/\(calls) calls"
        }
        return "cost \(cost), cache read \(read.text(calls)) / write \(written.text(calls))"
    }
}

extension TaskBasis.Model {
    func acceptsAstraRate(method: CloudConnectionMethod?) -> Bool {
        method == .openAIKey && provider == .openAI && connection != nil &&
            endpoint == CloudConnectionMethod.openAIKey.endpoint && identifier == AstraTokenRate.model
    }
}

private struct CacheCount {
    var known = 0
    var sum: Int? = 0

    mutating func add(_ value: Int?) {
        guard let value, let current = sum else { return }
        known += 1
        let next = current.addingReportingOverflow(value)
        sum = next.overflow ? nil : next.partialValue
    }

    func text(_ calls: Int) -> String {
        guard let sum, known > 0 else { return "unknown" }
        return known == calls ? String(sum) : "\(sum) (\(known)/\(calls) calls)"
    }
}
