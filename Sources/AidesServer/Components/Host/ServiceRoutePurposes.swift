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

extension ServiceRoute {
    /// A query may offer two alternative model recipients. Check only the
    /// selected ones, but never drop a local reviewer from a cloud approval.
    /// Storage, automation and other mandatory route uses stay mandatory.
    func requireSelectedPurposes(_ grant: DataPurposeGrant?, caller: String, localModel: Bool?,
                                 now: Date = .now) throws {
        guard let grant, callers.contains(caller),
              let purpose = DataPurpose.destination(caller: caller, local: localModel),
              uses.contains(purpose) else { throw ComponentAdapterError.denied }
        let models: Set<DataPurpose> = [.localModel, .cloudModel]
        let selected = grant.allowed.intersection(models)
        if caller == "agent" {
            guard uses.contains(.display), selected.contains(purpose), selected.isSubset(of: uses),
                  purpose == .cloudModel || selected == [.localModel] else { throw ComponentAdapterError.denied }
        } else if !selected.isEmpty {
            throw ComponentAdapterError.denied
        }
        var route = self
        route.uses.subtract(models.subtracting(selected))
        try route.requirePurposes(grant, now: now)
    }
}

extension ServiceSession {
    func requireSelectedPurposes() throws {
        try route.requireSelectedPurposes(request.purposeGrant, caller: request.caller, localModel: request.localModel)
    }
}
