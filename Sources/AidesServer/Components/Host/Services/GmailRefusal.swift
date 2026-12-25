import AidesCore
import Foundation

/// Publish only protocol-level states. Never copy a provider error, a
/// mailbox address or a response body into a View or receipt.
enum GmailRefusal: Error, Equatable {
    case restricted, rateLimited(Int), unavailable

    init?(_ response: ServiceResponse) {
        switch response.status {
        case 429: break
        case 403:
            let body = try? JSONDecoder().decode(CJ.self,from:response.body)
            let reasons = body?["error"]?["errors"]?.list.compactMap { $0["reason"]?.stringValue } ?? []
            if Set(reasons).isDisjoint(with:["rateLimitExceeded","userRateLimitExceeded","dailyLimitExceeded","quotaExceeded"]) {
                self = .restricted
                return
            }
        case 401: self = .restricted; return
        case 500...599: self = .unavailable; return
        default: return nil
        }
        self = .rateLimited(min(max(response.retryAfter ?? 60,1),86_400))
    }

    func result(_ session: ServiceSession) throws -> CJ {
        guard !session.possibleMutation else { throw ComponentAdapterError.unknown }
        let operation = session.route.operation
        let list = ["folders","inbox","thread"].contains(operation)
        guard list || ["open","change","trash","folderrename","folderdelete"].contains(operation)
        else { throw self == .restricted ? ComponentAdapterError.denied : .unavailable }
        var output: [String:CJ] = list ? ["items":.array([])] : [:]
        switch self {
        case .restricted: output["status"] = .string("restricted")
        case .rateLimited(let seconds):
            output["status"] = .string("rateLimited")
            output["retryAfter"] = .int(seconds)
        case .unavailable: output["status"] = .string("unavailable")
        }
        return .object(output)
    }
}

/// Shared across all Areas and paired readers of this credential generation.
/// No automatic retry, even after the provider's delay has elapsed.
actor GmailBackoff {
    static let shared = GmailBackoff()
    private var deadlines: [UUID:ContinuousClock.Instant] = [:]

    func check(_ key: UUID, now: ContinuousClock.Instant = .now) throws {
        guard let end = deadlines[key] else { return }
        guard now < end else { deadlines[key] = nil; return }
        let remaining = (end - now).components
        throw GmailRefusal.rateLimited(Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
    }

    func record(_ issue: GmailRefusal, for key: UUID, now: ContinuousClock.Instant = .now) {
        guard case .rateLimited(let seconds) = issue else { return }
        deadlines = deadlines.filter { $0.value > now }
        deadlines[key] = max(deadlines[key] ?? now,now + .seconds(seconds))
    }
}

extension GmailMail {
    func checked(_ response: ServiceResponse, write: Bool = false) async throws -> ServiceResponse {
        guard let refusal = GmailRefusal(response) else { return response }
        await GmailBackoff.shared.record(refusal,for:account.generation)
        // A 4xx on the mutation itself conclusively refuses it. A failed GET
        // after a mutation cannot establish whether the change took effect.
        if write, response.status < 500 { session.rejectSpecializedMutation() }
        throw refusal
    }
}
