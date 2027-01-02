import AidesCore
import Foundation

/// Workspace-local, non-Codable leases. Both a pending query and its eventual
/// count are removed in the same transaction as a change to their authority.
struct HubSpotCounters: Sendable {
    struct Key: Hashable, Sendable {
        let device: UUID
        let account: UUID
        let generation: UUID
        let binding: UUID
        let areaEpoch: UUID?
        let portal: String
        let sources: Set<String>
        let connectionLease: UUID

        func valid(in state: ServerState) -> Bool {
            guard (try? state.requirePairedDevice(device)) != nil,
                  (try? state.connectionLease(account)) == connectionLease,
                  let row = state.components.connections[account], row["generation"] == .id(generation),
                  let subject = row["subject"]?.stringValue, (try? HubSpotReview.split(subject).portal) == portal,
                  state.components.settings[binding]?["connection"] == .id(account),
                  let active = try? state.activeBinding(binding), active.entry == "hubspot",
                  state.componentEpoch(active) == areaEpoch,
                  let operation = state.installed?[active.component]?.definition(active)?["operations"]?.list.first(
                    where: { $0["id"] == .string("due") }),
                  let live = try? DataPurposePolicy.grant(for: operation, binding: active, state: state, resource: portal)
            else { return false }
            return live.sources == sources && live.permits(.display, current: sources)
        }
    }

    private struct Entry: Sendable {
        let id: UUID
        let deadline: Date
        var result: CJ?
    }
    private var entries: [Key: Entry] = [:]
    var isEmpty: Bool { entries.isEmpty }

    /// Check pruning without exposing account keys or private results to sync.
    func hasSameLeases(as previous: Self) -> Bool {
        entries.count == previous.entries.count && entries.allSatisfy { previous.entries[$0.key]?.id == $0.value.id }
    }

    // A pending lease is not a result. finish() publishes exactly once per
    // lease, so its opaque ID identifies a committed, row-free projection.
    func hasSamePublishedCounts(as previous: Self) -> Bool {
        entries.filter { $0.value.result != nil }.mapValues(\.id) ==
            previous.entries.filter { $0.value.result != nil }.mapValues(\.id)
    }

    func publication(binding: UUID, device: UUID, portal: String, state: ServerState, now: Date = .now) -> UUID? {
        entries.first { key, entry in
            key.device == device && key.binding == binding && key.portal == portal &&
            entry.result != nil && entry.deadline > now && key.valid(in: state)
        }?.value.id
    }

    mutating func prune(in state: ServerState, now: Date = .now) {
        entries = entries.filter { $0.value.deadline > now && $0.key.valid(in: state) }
    }

    mutating func begin(_ key: Key, deadline: Date) throws -> UUID {
        guard deadline > .now else { throw ComponentAdapterError.denied }
        guard entries[key] != nil || entries.count < 64 else { throw ComponentAdapterError.limit }
        let id = UUID()
        entries[key] = Entry(id: id, deadline: deadline)
        return id
    }

    mutating func finish(_ result: CJ, key: Key, lease: UUID, scope: HubSpotScope) throws {
        guard let entry = entries[key], entry.id == lease, entry.result == nil,
              entry.deadline > .now, scope.operation == .due, scope.portal == key.portal
        else { throw ComponentAdapterError.denied }
        if result["status"] == .string("unknown") {
            entries[key] = nil
            return
        }
        // Compare the entire projection, including its header. No additional
        // data from the remote response can ride along with a count.
        guard let status = result["status"]?.stringValue, ["ok", "partial"].contains(status),
              let n = result["items"]?.list.first?["count"]?.intValue, (0...100).contains(n),
              result == (try scope.result([.object(["count": .int(n)])], status: status))
        else { throw ComponentAdapterError.invalid }
        entries[key]?.result = result
    }

    func get(_ key: Key, now: Date) -> CJ? {
        guard let entry = entries[key], now < entry.deadline else { return nil }
        return entry.result
    }

    mutating func cancel(_ account: UUID, lease: UUID?) {
        entries = entries.filter { $0.key.account != account || (lease != nil && $0.value.id != lease) }
    }

    static func scheduleExpiry(_ id: UUID, deadline: Date, store: StateStore<ServerState>) {
        // Capture only the nonce and deadline, never a portal or a snapshot.
        Task { [weak store] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            guard let store, await store.snapshot().context.hubSpotCounters.entries.values.contains(where: { $0.id == id })
            else { return }
            try? await store.update { state in
                state.context.hubSpotCounters.entries = state.context.hubSpotCounters.entries.filter { $0.value.id != id }
            }
        }
    }
}

extension ServerState {
    mutating func pruneHubSpotCounters() {
        guard !context.hubSpotCounters.isEmpty else { return }
        var counters = context.hubSpotCounters
        counters.prune(in: self)
        context.hubSpotCounters = counters
    }

    mutating func beginHubSpotCount(_ key: HubSpotCounters.Key, deadline: Date) throws -> UUID {
        guard key.valid(in: self) else { throw ComponentAdapterError.denied }
        return try context.hubSpotCounters.begin(key, deadline: deadline)
    }

    mutating func finishHubSpotCount(_ result: CJ, key: HubSpotCounters.Key, lease: UUID, scope: HubSpotScope) throws {
        guard key.valid(in: self) else { throw ComponentAdapterError.denied }
        try context.hubSpotCounters.finish(result, key: key, lease: lease, scope: scope)
    }
}
