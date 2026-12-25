import Synchronization

/// A local ceiling, never an estimate of the account's remaining quota. The
/// provider also counts other devices, IPs and apps. Only keep monotonic times.
package final class WeatherQuota: Sendable {
    package enum Provider: Sendable {
        case apple, openMeteo
    }

    private struct Window {
        var attempts = [ContinuousClock.Instant]()
        var resume: ContinuousClock.Instant?
    }

    private let window = Mutex(Window())
    private let minute: Int
    private let hour: Int

    package init(_ provider: Provider) {
        // At most 300 * 24 * 31 forecasts per process. Even counting a
        // separate WeatherKit attribution lookup this stays below 500k.
        // Open-Meteo's single-point forecast is below 10k/day and 300k/month.
        minute = provider == .apple ? 8 : 60
        hour = provider == .apple ? 300 : 360
    }

    package func reserve(at now: ContinuousClock.Instant = .now) -> Bool {
        window.withLock { state in
            if let resume = state.resume, resume > now { return false }
            state.attempts.removeAll { $0.duration(to: now) >= .seconds(3600) }
            guard state.attempts.count < hour,
                  state.attempts.lazy.filter({ $0.duration(to: now) < .seconds(60) }).prefix(minute).count < minute
            else { return false }
            state.attempts.append(now)
            return true
        }
    }

    package func throttle(seconds: Int?, at now: ContinuousClock.Instant = .now) {
        window.withLock { state in
            let next = now.advanced(by: .seconds(min(86_400, max(60, seconds ?? 60))))
            state.resume = max(next, state.resume ?? now)
        }
    }
}
