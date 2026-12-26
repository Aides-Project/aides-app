import AidesCore
import Foundation

enum GroupS13: MCPAuthorizationSource {
    static var reviewedMCP: [MCPAuthorization] { HubSpotMCP.reviewedMCP }
    static let routes = HubSpotScope.Operation.allCases.map(\.route)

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
            portal: scope.portal, sources: grant.sources, connectionLease: try state.connectionLease(account.id))
        if request.caller == "widget" {
            guard scope.operation == .due else { throw ComponentAdapterError.denied }
            if key.valid(in: state), let result = state.context.hubSpotCounters.get(key, now: .now) {
                try await session.check()
                return result
            }
            return try scope.result([], status: "login")
        }
        guard request.caller == "view" else { throw ComponentAdapterError.denied }
        let lease: UUID?
        if scope.operation == .due {
            let deadline = min(grant.expiresAt, scope.now.addingTimeInterval(60))
            let id = try await request.store.update { current in
                try current.beginHubSpotCount(key, deadline: deadline)
            }
            HubSpotCounters.scheduleExpiry(id, deadline: deadline, store: request.store)
            lease = id
        } else {
            lease = nil
        }
        do {
            let channel = try await HubSpotMCP.open(session)
            let output = try await run(scope, channel: channel, operations: operations)
            try await session.check()
            try session.requireSelectedPurposes()
            if let lease {
                try await request.store.update { current in
                    try Task.checkCancellation()
                    try current.finishHubSpotCount(output, key: key, lease: lease, scope: scope)
                }
            }
            return output
        } catch {
            // Do not display earlier totals after a live request fails.
            try? await request.store.update { current in
                current.context.hubSpotCounters.cancel(account.id, lease: lease)
            }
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
