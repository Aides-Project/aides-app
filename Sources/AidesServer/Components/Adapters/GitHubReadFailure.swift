import Foundation

/// Only these fixed, data-free failures can cross the sandbox boundary for
/// independent repository reads. A policy denial is never a provider failure.
enum GitHubReadFailure: String, Error, Sendable {
    case expired, missing, denied, limit, failed, unavailable, patChecks

    static func provider(_ response: HTTPURLResponse) -> Self? {
        switch response.statusCode {
        case 200: return nil
        case 401: return .expired
        case 403:
            if response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
                response.value(forHTTPHeaderField: "Retry-After") != nil { return .limit }
            return .denied
        case 404: return .missing
        case 429: return .limit
        case 408, 500...599: return .unavailable
        default: return .failed
        }
    }
}
