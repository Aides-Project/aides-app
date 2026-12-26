import AidesCore
import Foundation

enum GroupS13: MCPAuthorizationSource {
    static var reviewedMCP: [MCPAuthorization] { HubSpotMCP.reviewedMCP }
    static let routes = HubSpotScope.Operation.allCases.map(\.route)
    private static let counters = HubSpotCounters()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        try session.requireSelectedPurposes()
        try await session.check()
        let account = try session.principal()
        guard request.profile == "hubspot", request.binding.entry == "hubspot", account.scopes == ["read"],
              let grant = request.purposeGrant, !reviewedMCP.isEmpty else { throw ComponentAdapterError.unavailable }
        let scope = try HubSpotScope(operation: session.route.operation, caller: request.caller,
            subject: account.subject, selector: request.selector, input: request.input, now: .now)
        let operations = Set(request.settings["operations"]?.strings ?? [])
        guard operations.contains(session.route.operation) else { throw ComponentAdapterError.denied }
        let state = await request.store.snapshot()
        let key = HubSpotCounters.Key(device: request.device, account: account.id, generation: account.generation,
            binding: request.binding.id, areaEpoch: state.components.areaEpochs?[request.binding.area],
            portal: scope.portal, sources: grant.sources)
        if request.caller == "widget" {
            guard scope.operation == .due else { throw ComponentAdapterError.denied }
            if let result = await counters.get(key, now: .now) {
                try await session.check()
                return result
            }
            return try scope.result([], status: "login")
        }
        guard request.caller == "view" else { throw ComponentAdapterError.denied }
        let lease = scope.operation == .due ? await counters.begin(key) : nil
        do {
            let channel = try await HubSpotMCP.open(session)
            let output = try await run(scope, channel: channel, operations: operations)
            try await session.check()
            try session.requireSelectedPurposes()
            if let lease {
                await counters.save(output, key: key, grant: grant, asOf: scope.now, lease: lease)
            }
            return output
        } catch {
            // Do not display earlier totals after a live request fails.
            await counters.clear(account.id)
            throw error
        }
    }

    static func run(_ scope: HubSpotScope, channel: HubSpotMCP, operations: Set<String>) async throws -> CJ {
        guard scope.portal == channel.portal, operations.contains(scope.operation.rawValue) else {
            throw ComponentAdapterError.denied
        }
        return try await HubSpotCRM(scope: scope, read: { tool, arguments in
            switch tool {
            case .schema: return try await channel.read(.schema, arguments: arguments)
            case .objects: return try await channel.read(.objects, arguments: arguments)
            case .search:
                try await HubSpotSearchGate.shared.acquire(scope.portal)
                return try await channel.read(.search, arguments: arguments)
            }
        }, activityChecks: operations.isSuperset(of: ["activities", "tasks"])).run()
    }
}

/// A short-lived display lease for a single aggregate, not a background
/// credential. Changes to installation, selection, permissions, operation or
/// binding alter the grant's source fingerprints. Never carry a CRM row.
actor HubSpotCounters {
    struct Key: Hashable, Sendable {
        let device: UUID
        let account: UUID
        let generation: UUID
        let binding: UUID
        let areaEpoch: UUID?
        let portal: String
        let sources: Set<String>
    }

    private struct Counter {
        let value: CJ
        let expiry: Date
        let id: UUID
    }
    private var entries: [Key: Counter] = [:]

    private var pending: [Key: UUID] = [:]

    func begin(_ key: Key) -> UUID? {
        entries[key] = nil
        guard pending.count < 64 else { return nil }
        let nonce = UUID()
        pending[key] = nonce
        return nonce
    }

    func save(_ result: CJ, key: Key, grant: DataPurposeGrant, asOf: Date, lease: UUID) {
        guard pending[key] == lease else { return }
        pending[key] = nil
        let deadline = min(grant.expiresAt, asOf.addingTimeInterval(60))
        guard deadline > .now, grant.permits(.display, current: key.sources),
              result["resource"] == .string(key.portal),
              result["status"] == .string("ok") || result["status"] == .string("partial"),
              let rows = result["items"]?.arrayValue, rows.count == 1,
              let n = rows.first?["count"]?.intValue, (0...100).contains(n),
              rows == [.object(["count": .int(n)])] else { return }
        entries = entries.filter { $0.value.expiry > .now }
        guard entries.count < 64 else { return }
        let id = UUID()
        entries[key] = Counter(value: result, expiry: deadline, id: id)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            await self?.expire(key, id: id)
        }
    }

    private func expire(_ key: Key, id: UUID) {
        if entries[key]?.id == id { entries[key] = nil }
    }

    func get(_ key: Key, now: Date) -> CJ? {
        guard let entry = entries[key], now < entry.expiry else {
            entries[key] = nil
            return nil
        }
        return entry.value
    }

    func clear(_ account: UUID) {
        pending = pending.filter { $0.key.account != account }
        entries = entries.filter { $0.key.account != account }
    }
}

/// Search has a separate five-per-second budget shared by a portal's
/// interactive users. No automatic retries on a quota refusal.
private actor HubSpotSearchGate {
    static let shared = HubSpotSearchGate()
    private var next: [String: ContinuousClock.Instant] = [:]

    func acquire(_ portal: String) async throws {
        while let deadline = next[portal], deadline > .now {
            try await Task.sleep(until: deadline, clock: .continuous)
        }
        try Task.checkCancellation()
        next = next.filter { $0.value > .now }
        next[portal] = .now + .milliseconds(210)
    }
}
