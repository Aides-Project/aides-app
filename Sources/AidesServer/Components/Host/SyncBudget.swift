import AidesCore
import Foundation

/// Installed only around a trusted sync adapter. Shared by all child tasks
/// and protocols, including requests during identity verification.
actor SyncBudget {
    @TaskLocal static var current: SyncBudget?

    let rule: UUID
    private let request: HostRequest
    private let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    private var requests = 48
    private var bytes = 16 << 20
    private var busy = false
    private var started = false
    private var projection: CJ?
    private var throttle: Int?

    init(request: HostRequest, rule: UUID) {
        self.request = request
        self.rule = rule
    }

    func check() async throws {
        try Task.checkCancellation()
        try await request.check()
        // A paused or expired rule may retain its connector grant. Verify
        // event ownership as well, even for child requests without a page.
        let state = await request.store.snapshot()
        guard let owner = try? state.ownedRule(rule, event: request.id), owner.binding == request.binding.id else {
            throw ComponentAdapterError.denied
        }
        if let throttle { throw SyncFailure.rateLimited(seconds: throttle) }
        guard ContinuousClock.now < deadline else { throw ComponentAdapterError.limit }
    }

    func begin(_ event: UUID) throws {
        guard !started, request.id == event else { throw ComponentAdapterError.denied }
        started = true
    }

    func projected(_ result: CJ) async throws {
        try await check()
        guard started, projection == nil else { throw ComponentAdapterError.invalid }
        projection = result
    }

    func finish(_ result: CJ) async throws {
        try await check()
        guard projection == result, !busy else { throw ComponentAdapterError.invalid }
    }

    func reserve(sending: Int, timeout: Int) async throws -> (bytes: Int, seconds: Int) {
        try await check()
        let seconds = Int(ContinuousClock.now.duration(to: deadline).components.seconds)
        guard !busy, requests > 0, sending >= 0, bytes > sending, seconds > 0 else {
            throw ComponentAdapterError.limit
        }
        requests -= 1
        bytes -= sending
        busy = true
        return (bytes, min(seconds, timeout))
    }

    func account(_ count: Int) throws {
        guard count >= 0, count <= bytes else { throw ComponentAdapterError.limit }
        bytes -= count
    }

    func release(_ response: ServiceResponse? = nil) async throws {
        busy = false
        if let response, [429, 503].contains(response.status) {
            // A cancellation racing the response cannot erase Retry-After.
            // SyncHost checks event ownership again when recording it.
            let seconds = max(0, response.retryAfter ?? 60)
            throttle = seconds
            throw SyncFailure.rateLimited(seconds: seconds)
        }
        try await check()
    }
}

enum SyncIssue: Codable, Equatable {
    case conflict, invalid, limit, unavailable, unknown
    case throttled(Int)

    init(_ error: any Error) {
        switch error {
        case SyncFailure.rateLimited(let seconds): self = .throttled(min(253_402_300_799, max(0, seconds)))
        case ComponentAdapterError.conflict, ServiceTransportError.pagination: self = .conflict
        case ComponentAdapterError.invalid: self = .invalid
        case ComponentAdapterError.limit, ServiceTransportError.limit: self = .limit
        case ComponentAdapterError.unknown: self = .unknown
        default: self = .unavailable
        }
    }

    var label: String {
        switch self {
        case .conflict: "conflict"
        case .invalid: "invalid"
        case .limit: "limit"
        case .unavailable: "unavailable"
        case .unknown: "unknown"
        case .throttled: "throttled"
        }
    }
}
