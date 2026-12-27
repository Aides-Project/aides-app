import AidesCore
import CryptoKit
import Foundation

extension ServerState {
    /// Run on the host before membership normalization or recovery. Use the
    /// persisted definitions even for a missing or damaged package. Migration
    /// only withdraws authority and must never load or invoke the connector.
    @discardableResult
    mutating func migratePausedComponents(registry _: ComponentRegistry, now: Date = .now,
                                          revoke: (Set<UUID>) -> Void = { _ in }) throws -> Bool {
        guard components.pauseMigrationVersion == nil || components.pauseMigrationVersion == 1 else {
            throw StorageError("Update Aides before opening this workspace's component settings.")
        }
        guard components.pauseMigrationVersion == nil || components.pausedAreas != nil ||
                components.memberPauses != nil else { return false }

        // No partial state escapes, even when called outside a store transaction.
        var next = self
        let revoked = try next.replaceComponentPauses(now: now)
        try Task.checkCancellation()
        self = next
        revoke(revoked)
        return true
    }

    // The same old backup should not raise the same one-time notice again.
    // Derive a stable display token without exposing or reusing a grant epoch.
    private func pauseNotice(_ key: String, area: UUID, epoch: UUID?) -> UUID {
        let fields = ["component-pause-v1", workspaceID?.uuidString ?? "", area.uuidString,
                      key, epoch?.uuidString ?? ""]
        var bytes = Array(SHA256.hash(data: Data(fields.joined(separator: "/").utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private mutating func replaceComponentPauses(now: Date) throws -> Set<UUID> {
        let areaEpochs = components.areaEpochs
        let whole = components.pausedAreas ?? []
        let legacy = components.memberPauses ?? [:]
        let members = componentMembership
        var affected = [UUID:Set<String>]()
        for (area, rows) in legacy {
            for (key, row) in rows {
                if row.paused {
                    affected[area, default: []].insert(key)
                } else if !whole.contains(area), components.memberEpochs?[area]?[key] == nil {
                    // The old host kept a fence on resume and on leave.
                    if components.memberEpochs == nil { components.memberEpochs = [:] }
                    components.memberEpochs?[area, default: [:]][key] = row.epoch
                }
            }
        }
        for area in whole {
            // Include orphaned installations and all project / account grants.
            // An explicitly empty membership stays empty, including for an
            // Area with stale bindings. A dataset alone never creates a member.
            let keys = components.areaMembers?[area] ?? members[area] ?? []
            affected[area, default: []].formUnion(keys)
            if components.areaEpochs == nil { components.areaEpochs = [:] }
            components.areaEpochs?[area] = UUID()
            components.memberEpochs?[area] = nil
        }
        for binding in bindings ?? [] {
            // An explicit roster also restricted access, even when the Area
            // was never paused. Do not carry dormant grants across a future
            // join. A missing legacy roster still derives members from grants.
            let excluded = components.areaMembers != nil &&
                members[binding.area]?.contains(binding.component) != true
            if whole.contains(binding.area) || excluded {
                affected[binding.area, default: []].insert(binding.component)
            }
        }

        let revoked = try retireComponentAccess(affected, whole: whole, now: now)
        for (area, keys) in affected {
            for key in keys where members[area]?.contains(key) == true {
                if components.pauseMigrationNotices == nil { components.pauseMigrationNotices = [:] }
                let token = pauseNotice(key, area: area, epoch: legacy[area]?[key]?.epoch ?? areaEpochs?[area])
                components.pauseMigrationNotices?[area, default: [:]][key] = token
            }
        }
        if components.areaMembers != nil || bindings?.isEmpty == false || !whole.isEmpty || !legacy.isEmpty {
            migrateComponentMembership()
        }
        components.pausedAreas = nil
        components.memberPauses = nil
        components.pauseMigrationVersion = 1
        return revoked
    }

    /// A restored, already-migrated snapshot can still contain a binding
    /// outside its explicit roster. Membership must never revive that grant
    /// or its jobs, even when activation correctly left the row for review.
    mutating func retireOrphanedAccessBeforeJoin(_ key: String, in area: UUID) throws -> Set<UUID> {
        let grants = (bindings ?? []).filter { $0.area == area && $0.component == key }
        guard !grants.isEmpty else { return [] }
        let ids = Set(grants.map(\.id))
        guard grants.contains(where: \.enabled) || components.rules.values.contains(where: {
            $0["enabled"] == .bool(true) && $0["binding"]?.uuid.map(ids.contains) == true
        }) else { return [] }
        return try retireComponentAccess([area: [key]], whole: [], now: .now)
    }

    private mutating func retireComponentAccess(_ affected: [UUID:Set<String>], whole: Set<UUID>,
                                                 now: Date) throws -> Set<UUID> {
        var retired = [UUID:ComponentBinding]()
        // Even an empty Area can still have an automation whose binding is
        // missing. A whole-Area restriction covers every one of those rules.
        for area in whole.union(affected.keys) {
            try Task.checkCancellation()
            let keys = affected[area] ?? []
            try disablePausedRules(in: area, installations: whole.contains(area) ? nil : keys, now: now)
            for key in keys {
                try Task.checkCancellation()
                rotateComponentEpoch(key, in: area)
                let old = try disablePausedFeatures(in: area, installation: key)
                try retired.merge(old) { _, _ in
                    throw StorageError("Duplicate component binding. Check the workspace backup before retrying.")
                }
            }
        }

        // A source picker can be in progress before any binding exists.
        context.appleChoices = context.appleChoices.filter { _, choice in
            let grant = choice.proposal
            return !whole.contains(grant.area) && affected[grant.area]?.contains(grant.component) != true
        }
        context.resourceChoices = context.resourceChoices.filter { _, choice in
            guard let key = choice.request["installation"]?.uuid?.uuidString else { return true }
            return !whole.contains(choice.area) && affected[choice.area]?.contains(key) != true
        }
        return suspendComponentWork(Set(retired.keys), retired: retired)
    }
}
