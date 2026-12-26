import Foundation

/// Automatic reads in this runtime always commit a projection or a resumable
/// checkpoint. A one-turn read grant cannot be used to create one.
struct AutomationAuthority {
    let lock: String
    let grant: DataPurposeGrant?

    static func pins(_ live: DataPurposeGrant?, summarizing: Bool, now: Date = .now) throws -> [String] {
        guard let live else { return [] } // Preserve legacy lock bytes.
        guard live.permits(.automation, current: live.sources, now: now),
              live.permits(.storage, current: live.sources, now: now),
              !summarizing || live.permits(.localModel, current: live.sources, now: now)
        else { throw ComponentAdapterError.denied }
        // Sets are not deterministically Codable. The rolling retention deadline
        // belongs to the first queued/read record, not the schedule identity.
        return ["data-purpose-v1"] + live.sources.sorted() + live.allowed.map(\.rawValue).sorted()
    }

    func check(_ prior: DataPurposeGrant?, retained: Bool, now: Date = .now) throws {
        if let grant, now >= grant.expiresAt { throw ComponentAdapterError.denied }
        guard let prior else {
            if retained && grant != nil { throw ComponentAdapterError.denied }
            return
        }
        guard let grant, prior.sources == grant.sources, prior.allowed == grant.allowed,
              prior.permits(.storage, current: grant.sources, now: now),
              prior.permits(.automation, current: grant.sources, now: now)
        else { throw ComponentAdapterError.denied }
    }
}
