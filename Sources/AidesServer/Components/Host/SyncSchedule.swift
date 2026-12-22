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

    var syncStale: Bool {
        guard let lastRefresh else { return true }
        let now = Int(Date().timeIntervalSince1970)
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
        etag = nil
        resumes = nil
    }
}

extension ServerState {
    mutating func retireSyncs(binding: UUID? = nil, device: UUID? = nil) {
        for (key, raw) in components.rules where raw["network"] == .bool(true) &&
            ((binding != nil && raw["binding"]?.uuid == binding) || (device != nil && raw["device"]?.uuid == device)) {
            components.sync?[key] = nil
            guard var rule = try? automation(raw) else { components.rules[key] = nil; continue }
            rule.clearSync()
            rule.enabled = false
            rule.pending.removeAll()
            rule.current = nil
            rule.status = .revoked
            components.rules[key] = try? .encoding(rule)
        }
    }
}
