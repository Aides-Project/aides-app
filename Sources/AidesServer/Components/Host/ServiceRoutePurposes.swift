import Foundation

extension ServiceRoute {
    /// For adapters that require every declared use at dispatch. A scheduled
    /// refresh stores a checkpoint. Display belongs to the separate cache read
    /// and AutomationRule.visibleResult, never to the refresh itself.
    func requirePurposes(_ grant: DataPurposeGrant?, now: Date = .now) throws {
        guard let grant, grant.expiresAt > now, !uses.isEmpty else { throw ComponentAdapterError.denied }
        var required = uses
        if action == "refresh" {
            guard callers == ["automation"], required.isSuperset(of: [.storage, .automation]) else {
                throw ComponentAdapterError.denied
            }
            required.remove(.display)
        }
        guard required.isSubset(of: DataPurposePolicy.sensitivity(for: profile)),
              required.allSatisfy({ grant.permits($0, current: grant.sources, now: now) })
        else { throw ComponentAdapterError.denied }
    }
}
