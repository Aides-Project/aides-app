import AidesCore
import Foundation

/// A missing selection explicitly covers the whole identity. An empty,
/// malformed or duplicate selection must never widen a single-connection edit.
struct RetirementScope: Encodable, Sendable, Equatable {
    let workspace: UUID
    let device: UUID
    let revision: Int
    let identity: UUID
    let selection: [UUID]?
    let removing: Bool
    // Absent in legacy requests and ordinary local disconnects. Keep the
    // choice in the receipt digest and in-flight deduplication identity.
    private(set) var xeroRevokeAll: Bool?

    var previewScope: Self {
        var copy = self
        copy.xeroRevokeAll = nil
        return copy
    }

    init(_ p: CJ, device: UUID) throws {
        let action = try p.field("action")
        guard let revision = p["revision"]?.intValue else { throw ComponentAdapterError.invalid }
        let fields = "action workspaceID revision hostCapabilities account connections "
        switch action {
        case "accountImpact":
            try p.fields(fields + "remove", action)
            guard let remove = p["remove"]?.boolValue else { throw ComponentAdapterError.invalid }
            removing = remove
        case "accountDisconnect", "accountRemove":
            try p.fields(fields + "preview xeroRevokeAll", action)
            if let decision = p["xeroRevokeAll"] {
                guard decision == .bool(true) else { throw ComponentAdapterError.invalid }
                xeroRevokeAll = true
            }
            _ = try p.identifier("preview")
            removing = action == "accountRemove"
        default: throw ComponentAdapterError.invalid
        }
        workspace = try p.identifier("workspaceID")
        identity = try p.identifier("account")
        self.device = device
        self.revision = revision
        if let raw = p["connections"] {
            let ids = raw.list.compactMap(\.uuid)
            guard !ids.isEmpty, ids.count == raw.list.count, Set(ids).count == ids.count
            else { throw ComponentAdapterError.invalid }
            selection = ids.sorted()
        } else { selection = nil }
    }
}

/// Only the preview challenge and aggregate impact leave the host. The stamp
/// includes the selected generations and the private content revision. A
/// restart expires previews but never forgets a committed retirement receipt.
actor RetirementReviews {
    static let shared = RetirementReviews()
    private struct Review {
        let store: ObjectIdentifier
        let scope: RetirementScope
        let stamp: String
        let expires: ContinuousClock.Instant
    }
    private var previews: [UUID:Review] = [:]
    private struct InFlight {
        let store: ObjectIdentifier
        let scope: RetirementScope
        var waiters: [CheckedContinuation<RetirementReceipt, any Error>] = []
    }
    private var active: [UUID:InFlight] = [:]

    #if DEBUG
    func hasWaiter(_ id: UUID) -> Bool { active[id]?.waiters.isEmpty == false }
    #endif

    /// Join a duplicate confirmation while its platform result is pending.
    /// Concurrent callers get the same final receipt, not the provisional
    /// cleanup state committed just before the first network request.
    func confirm(_ id: UUID, scope: RetirementScope, store: ObjectIdentifier,
                 perform: @Sendable (String?) async throws -> RetirementReceipt) async throws -> RetirementReceipt {
        if let running = active[id] {
            guard running.scope == scope, running.store == store, running.waiters.count < 32
            else { throw ComponentAdapterError.conflict }
            return try await withCheckedThrowingContinuation { active[id]?.waiters.append($0) }
        }
        active[id] = InFlight(store:store, scope:scope)
        let result: Result<RetirementReceipt,any Error>
        do { result = .success(try await perform(stamp(id, scope:scope, store:store))) }
        catch { result = .failure(error) }
        let waiters = active.removeValue(forKey:id)?.waiters ?? []
        for waiter in waiters { waiter.resume(with:result) }
        return try result.get()
    }

    func present(_ scope: RetirementScope, stamp: String, store: ObjectIdentifier,
                 now: ContinuousClock.Instant = .now) -> UUID {
        previews = previews.filter { $0.value.expires > now }
        let own = previews.filter { $0.value.store == store && $0.value.scope.device == scope.device }
        let limit = own.count >= 16 ? own : previews.count >= 256 ? previews : [:]
        if let oldest = limit.min(by: { $0.value.expires < $1.value.expires }) { previews[oldest.key] = nil }
        let id = UUID()
        previews[id] = Review(store:store, scope:scope, stamp:stamp, expires:now + .seconds(300))
        return id
    }

    func stamp(_ id: UUID, scope: RetirementScope, store: ObjectIdentifier,
               now: ContinuousClock.Instant = .now) -> String? {
        guard let review = previews[id], review.store == store, review.scope == scope.previewScope, now < review.expires
        else { return nil }
        return review.stamp
    }
}

struct RetirementReceipt: Codable, Sendable {
    struct Outcome: Codable, Sendable {
        let connection: UUID
        var provider: String
        // Old receipts and unrelated providers omit this flag. It must
        // survive removal of both the connection and the account.
        var nextcloud: Bool?
        var xero: Bool?

        var projection: CJ {
            var fields: [String:CJ] = ["connection":.id(connection), "provider":.string(provider)]
            if xero == true { fields["xero"] = .bool(true) }
            if nextcloud == true { fields["nextcloud"] = .bool(true) }
            return .object(fields)
        }
    }

    /// These are immutable file identifiers, never paths or credentials.
    /// Retry can only unlink the retired generation in its original namespace.
    struct Residue: Codable, Sendable, Hashable {
        let generation: UUID
        let legacy: Bool
    }

    let id: UUID
    let scopeDigest: String
    let revision: Int
    let removing: Bool
    var pending: [Residue]
    var results: [Outcome]

    var projection: CJ {
        .object(["id":.id(id), "local":.string(removing ? "removed" : "disconnected"),
                 "cleanupPending":.bool(!pending.isEmpty), "results":.array(results.map(\.projection))])
    }

    static func decode(_ row: CJ, id: UUID) throws -> Self {
        let receipt = try JSONDecoder().decode(Self.self, from:JSONEncoder().encode(row))
        guard receipt.id == id else { throw ComponentAdapterError.invalid }
        return receipt
    }
}
