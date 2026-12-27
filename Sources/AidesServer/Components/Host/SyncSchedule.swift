import AidesCore
import Foundation

extension AutomationRule {
    func isSync(in state: ServerState) -> Bool {
        guard network == true, trigger == .schedule, model == nil, notification == nil,
              let grant = state.bindings?.first(where: { $0.id == binding }),
              let definition = state.installed?[grant.component]?.definition(grant),
              let op = definition["operations"]?.list.first(where: { $0["id"] == .string(operation) })
        else { return false }
        return HostCapability.isSync(op["execution"]) && HostContract.permits(op, "automation")
    }

    /// Called in the same StateStore transaction that claims an event. A
    /// second dispatcher may run for a different connection, not for another
    /// binding of this one. Waiting does not consume a slot or retry budget.
    func syncInFlight(in state: ServerState) -> Bool {
        guard isSync(in: state) else { return false }
        let connection = state.components.settings[binding]?["connection"]?.uuid
        return state.components.rules.contains { key, raw in
            guard key != id, raw["current"]?.uuid != nil, raw["network"] == .bool(true),
                  let other = raw["binding"]?.uuid else { return false }
            if let connection {
                return state.components.settings[other]?["connection"]?.uuid == connection
            }
            return other == binding
        }
    }

    func syncThrottle(in state: ServerState) -> Int? {
        guard let limits = state.components.syncThrottle,
              let connection = state.components.settings[binding]?["connection"]?.uuid,
              let until = limits[connection], isSync(in: state) else { return nil }
        return until
    }

    var syncStale: Bool { stale(at: .now) }

    func stale(at date: Date) -> Bool {
        guard let lastRefresh, lastRefresh > 0 else { return true }
        let now = Int(date.timeIntervalSince1970)
        let lifetime = weekday == nil ? 25 * 3600 : 169 * 3600
        return syncIssue != nil || failures ?? 0 > 0 || lastRefresh > now ||
            now - lastRefresh >= lifetime || (next ?? Int.max) < now
    }

    mutating func recoverSync(in state: ServerState) -> Bool {
        guard isSync(in: state), (try? validate(state)) != nil, call == nil, spent > 0,
              let current, let lost = events.first(where: { $0.id == current }),
              (resumes ?? 0) < 3, syncIssue == nil else { return false }
        // Only this already counted read can reclaim its slot, even at the
        // budget boundary. There is no write/model path through this check.
        resumes = (resumes ?? 0) + 1
        self.current = nil
        spent -= 1
        pending.insert(lost, at: 0)
        status = .queued
        return true
    }

    mutating func clearSync() {
        lastRefresh = nil
        syncIssue = nil
        result = nil
        workspaceResultPin = nil
        etag = nil
        resumes = nil
    }
}

/// A projected snapshot is not a new authorization. Pin its originating
/// rule until the service has finished mapping the view or widget output.
struct SyncLease: Sendable {
    let rule: UUID
    let reader: UUID
    let version: Int
    let lastRefresh: Int
    let lock: String
    let result: CJ
    // More than one update can have the same second and projected count.
    // Pin committed rows, not the draft, so pagination can continue in parallel.
    let publicationDigest: String

    func check(in state: ServerState) throws {
        guard let raw = state.components.rules[rule], let source = try? state.automation(raw),
              source.version == version, source.lock == lock, source.lastRefresh == lastRefresh,
              source.id == rule, let saved = try? state.components.checkpoint(rule),
              saved.lock == lock, (try? saved.publicationDigest()) == publicationDigest,
              source.visibleResult(in: state, to: reader) == result else { throw ComponentAdapterError.denied }
    }
}

extension ServerState {
    mutating func retireSyncs(binding: UUID? = nil, device: UUID? = nil, editingBinding: Bool = false) {
        // The device revocation transaction also fences non-network rules
        // and undelivered notices before the next dispatcher tick.
        var changed = false
        for (key, raw) in components.rules {
            let affected = binding != nil && raw["network"] == .bool(true) && raw["binding"]?.uuid == binding
            guard affected || device != nil else { continue }
            guard var rule = try? automation(raw) else {
                if affected || ["device","executor","recipient","approvedBy"].contains(where: { raw[$0]?.uuid == device }) {
                    components.sync?[key] = nil
                    components.rules[key] = nil
                    changed = true
                }
                continue
            }
            // A post-migration feature edit must not destroy the independent
            // disabled rule. A future explicit Resume compares the entire
            // original source lock. Revocations and upgrades still retire it.
            if editingBinding, affected, device == nil, !rule.enabled, rule.previousSelection != nil {
                components.sync?[key] = nil
                continue
            }
            if !affected, let device, rule.device != device, rule.executor != device,
               rule.recipient != device, rule.approvedBy != device {
                // Removing an unrelated administrator only cancels their
                // own manual events, not the independently scheduled grant.
                let pending = rule.pending.count
                rule.pending.removeAll { $0.requestedBy == device }
                let current = rule.events.first { $0.id == rule.current }?.requestedBy == device
                guard pending != rule.pending.count || current else { continue }
                if current {
                    rule.current = nil
                    components.sync?[key] = nil
                    rule.clearSync()
                }
                if rule.current == nil { rule.status = rule.pending.isEmpty ? .ready : .queued }
            } else {
                components.sync?[key] = nil
                rule.clearSync()
                rule.notification?.reset(at:.now)
                rule.enabled = false
                rule.pending.removeAll()
                rule.current = nil
                rule.status = .revoked
            }
            rule.version += 1
            components.rules[key] = try? .encoding(rule)
            changed = true
        }
        if changed, device != nil { contextRevision = (contextRevision ?? 0) + 1 }
    }
}
