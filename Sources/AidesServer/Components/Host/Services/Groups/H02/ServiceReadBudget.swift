import Foundation

/// Global to the host process. No keys, account identifiers or query data
/// enter this table. Wikimedia's Action API quota spans domains and users.
actor ServiceReadBudget {
    static let shared = ServiceReadBudget()

    enum Pool: Hashable {
        case wikimedia, met, anilist, analytics, search

        init?(host: String, path: String) {
            switch host {
            case "www.wikidata.org": self = .wikimedia
            case "collectionapi.metmuseum.org", "images.metmuseum.org", "images2.metmuseum.org": self = .met
            case "graphql.anilist.co": self = .anilist
            case "analyticsadmin.googleapis.com", "analyticsdata.googleapis.com": self = .analytics
            case "www.googleapis.com" where path.hasPrefix("/webmasters/v3/"): self = .search
            default:
                guard host.hasSuffix(".wikipedia.org") else { return nil }
                self = .wikimedia
            }
        }

        var spacing: Duration {
            switch self {
            case .wikimedia: .milliseconds(310) // < 200/minute, < 5/second
            case .met: .milliseconds(25)
            case .anilist: .milliseconds(2050) // Stay below the degraded 30/minute ceiling.
            case .analytics, .search: .milliseconds(100)
            }
        }

        func delay(elapsed: Duration, response: ServiceResponse?) -> Duration {
            let normal: Duration = self == .wikimedia && elapsed > .seconds(1) ? .seconds(5) : spacing
            if self == .anilist, let delay = response?.aniListDelay() { return max(normal, .seconds(delay)) }
            guard let response, [429, 503].contains(response.status) else { return normal }
            let seconds = min(253_402_300_799, response.retryAfter ?? 5)
            return max(normal, .seconds(max(5, seconds)))
        }
    }

    private var busy = Set<Pool>()
    private var available = [Pool: ContinuousClock.Instant]()

    /// Wait for normal pacing only. A provider refusal is returned to the
    /// adapter exactly once. No background replay or automatic write retry.
    func perform(_ pool: Pool, send: @Sendable () async throws -> ServiceResponse) async throws -> ServiceResponse {
        let deadline = ContinuousClock.now + .seconds(15)
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            guard now < deadline else { throw ComponentAdapterError.unavailable }
            if busy.contains(pool) {
                try await Task.sleep(for: .milliseconds(50))
            } else if let next = available[pool], next > now {
                let delay = now.duration(to: next)
                if delay > pool.spacing {
                    if SyncBudget.current != nil {
                        let parts = delay.components
                        throw SyncFailure.rateLimited(seconds: Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0))
                    }
                    throw ComponentAdapterError.unavailable
                }
                try await Task.sleep(until: next, clock: .continuous)
            } else { break }
        }
        busy.insert(pool)
        let start = ContinuousClock.now
        var result: ServiceResponse?
        defer {
            let end = ContinuousClock.now
            available[pool] = end + pool.delay(elapsed: start.duration(to: end), response: result)
            busy.remove(pool)
        }
        do {
            let response = try await send()
            result = response
            return response
        } catch SyncFailure.rateLimited(let seconds) {
            // SyncBudget may convert a refusal before returning the response.
            result = ServiceResponse(status: 429, headers: ["retry-after": String(seconds)], body: Data())
            throw SyncFailure.rateLimited(seconds: seconds)
        }
    }
}
