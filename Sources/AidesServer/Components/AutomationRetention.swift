import AidesCore
import Foundation

extension ServerState {
    /// Dispatcher preflight. Use the same reference date as CJ.encoding so
    /// an idle workspace never rewrites its database just to check a timer.
    func hasExpiredAutomationData(now: Date) -> Bool {
        components.rules.values.contains { raw in
            guard let grant = raw["purposeGrant"] else { return false }
            guard case .number(let deadline) = grant["expiresAt"] else { return true }
            return deadline <= now.timeIntervalSinceReferenceDate
        }
    }

    /// Also runs inside revision changes (including revocations) and at
    /// startup. A missed deadline cannot grant an extra read: validate()
    /// checks the original deadline even before this maintenance pass.
    @discardableResult
    mutating func pruneAutomationData(now: Date = .now) -> Bool {
        var changed = false
        for (id, raw) in components.rules where raw["purposeGrant"] != nil {
            guard var rule = try? automation(raw), rule.id == id, let grant = rule.purposeGrant else {
                components.rules[id] = nil
                components.sync?[id] = nil
                changed = true
                continue
            }
            let suspended = !componentsEnabled(rule.area) || !connectionEnabled(for: rule.binding)
            if !suspended, now < grant.expiresAt, (try? rule.validate(self, now: now)) != nil { continue }
            components.sync?[id] = nil
            rule.current = nil
            rule.pending.removeAll()
            rule.clearSync()
            rule.purposeGrant = nil
            // Preserve spent slots, deduplication, schedule and rate limits.
            // A subsequent slot can start a *fresh* full read only if the
            // original schedule is still authorized by the live provider.
            if rule.enabled {
                if !suspended && (try? rule.validate(self, now: now)) == nil {
                    rule.enabled = false
                    rule.status = .revoked
                } else {
                    rule.status = .ready
                }
            }
            rule.version += 1
            components.rules[id] = try? .encoding(rule)
            changed = true
        }
        if changed { contextRevision = (contextRevision ?? 0) + 1 }
        return changed
    }
}
