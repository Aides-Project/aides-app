import AidesCore
import Foundation
import Observation

/// Native-only, foreground disclosure. No record model, card payload, cached
/// selection or callback survives dismissal. A new click cancels the old read.
@MainActor @Observable
final class HealthTileSession {
    enum Metric: String {
        case sleep, activity, weight

        var name: String {
            switch self {
            case .sleep: ccText("Sleep", "睡眠")
            case .activity: ccText("Exercise", "运动")
            case .weight: ccText("Weight", "体重")
            }
        }
    }

    enum Result: Equatable {
        case loading, empty, offline, rateLimited, timedOut, denied, unavailable
        case average(Double, days: Int, partial: Bool, fetched: Date)

        init(_ response: ComponentJSON, metric: Metric) {
            switch response.text("status") {
            case "empty": self = .empty
            case "offline": self = .offline
            case "timeout", "timedOut": self = .timedOut
            case "denied", "forbidden": self = .denied
            case "rateLimited": self = .rateLimited
            case "ok", "partial":
                guard let current = response["current"],
                      current.text("unit") == (metric == .weight ? "kg" : "seconds"),
                      let days = current["valid"]?.intValue, (0...7).contains(days),
                      current["missing"]?.intValue == 7 - days,
                      let fetched = response["fetched"]?.intValue, fetched > 0 else {
                    self = .unavailable
                    return
                }
                if days == 0 { self = response.text("status") == "partial" ? .unavailable : .empty; return }
                guard case .number(let value) = current["mean"], value.isFinite, value >= 0,
                      value < Double(Int.max), metric != .weight || value <= 2205 else {
                    self = .unavailable
                    return
                }
                self = .average(value, days: days, partial: response.text("status") == "partial",
                                fetched: Date(timeIntervalSince1970: Double(fetched)))
            default: self = .unavailable
            }
        }
    }

    private(set) var metric: Metric?
    private(set) var result: Result?
    private(set) var deadline: Date?
    private var token: UUID?
    @ObservationIgnored private var work: Task<Void, Never>?

    func clear() {
        work?.cancel()
        work = nil
        token = nil
        metric = nil
        deadline = nil
        result = nil
    }

    @discardableResult
    func show(_ choice: Metric, source: String, until cutoff: Date,
              current: @escaping @MainActor () -> Bool,
              read: @escaping @MainActor () async throws -> ComponentJSON) -> Task<Void,Never>? {
        clear()
        guard cutoff > .now, current() else { return nil }
        let id = UUID()
        token = id
        metric = choice
        deadline = cutoff
        result = .loading
        work = Task {
            guard token == id, !Task.isCancelled else { return }
            guard current(), cutoff > .now else { clear(); return }
            let response: ComponentJSON
            do { response = try await read() }
            catch {
                guard token == id, !Task.isCancelled else { return }
                work = nil
                guard current(), cutoff > .now else { clear(); return }
                switch ExternalServiceState.classify(error) {
                case .timedOut: result = .timedOut
                case .offline: result = .offline
                case .rateLimited: result = .rateLimited
                case .insufficientPermissions: result = .denied
                default: result = .unavailable
                }
                return
            }
            guard token == id, !Task.isCancelled else { return }
            work = nil
            guard current(), cutoff > .now else { clear(); return }
            guard response.text("source") == source, let expires = response["expires"]?.intValue
            else { result = .unavailable; return }
            let expiry = Date(timeIntervalSince1970: Double(expires))
            guard expiry > .now else { clear(); return }
            deadline = min(expiry, cutoff)
            result = Result(response, metric: choice)
        }
        return work
    }
}
