import AidesCore
import Foundation
import Vapor

extension ServerState {
    // An existing grant proves prior membership. Owning a dataset alone does not.
    var componentMembership: [UUID:[String]] {
        var result = components.areaMembers ?? [:]
        let areas = Set(app.areas.map(\.id))
        if components.areaMembers == nil {
            for grant in bindings ?? [] {
                result[grant.area, default: []].append(grant.component)
            }
        }
        for (area,keys) in result {
            let active = Set(keys.filter { installed?[$0]?.storageKey == $0 })
            result[area] = areas.contains(area) && !active.isEmpty ? active.sorted() : nil
        }
        return result
    }

    mutating func migrateComponentMembership() {
        components.areaMembers = componentMembership
        let valid = Set(app.areas.map(\.id))
        components.pausedAreas?.formIntersection(valid)
        components.areaEpochs = components.areaEpochs?.filter { valid.contains($0.key) }
    }

    func componentsEnabled(_ area: UUID) -> Bool {
        components.pausedAreas?.contains(area) != true
    }

    func componentsAllowed(_ binding: ComponentBinding) -> Bool {
        componentsEnabled(binding.area) && connectionEnabled(for: binding.id) &&
            (components.areaMembers == nil || components.areaMembers?[binding.area]?.contains(binding.component) == true)
    }

    func requireMember(_ key: String, in area: UUID) throws {
        try requireArea(area)
        guard componentsEnabled(area), componentMembership[area]?.contains(key) == true else {
            throw Abort(.forbidden, reason: "Add the component to this Area and enable components before configuring it.")
        }
    }

    mutating func removeMember(_ key: String, from area: UUID) {
        components.areaMembers?[area]?.removeAll { $0 == key }
        if components.areaMembers?[area]?.isEmpty == true { components.areaMembers?[area] = nil }
    }

    mutating func cancelComponentReviews(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        revokeFileLocations(ids)
        for (task, turn) in context.mail where ids.contains(turn.binding) { context.mail[task] = nil }
        for (id, row) in components.receipts where row["status"] == .string("waiting") &&
            (row["binding"]?.uuid.map(ids.contains) == true || row["page"]?.uuid.map(ids.contains) == true) {
            var tombstone = row.objectValue ?? [:]
            tombstone["status"] = .string("denied")
            for field in ["payload","summary","review"] { tombstone[field] = nil }
            components.receipts[id] = .object(tombstone)
        }
    }

    mutating func editAreaComponents(_ request: CJ, registry: ComponentRegistry, now: Date = .now) throws {
        guard let workspaceID, request["workspaceID"]?.uuid == workspaceID else { throw Abort(.conflict) }
        let area = try request.identifier("area")
        try requireArea(area)
        migrateComponentMembership()
        let common = "action revision workspaceID area"
        if request["action"] == .string("areaEnabled") {
            try request.fields(common + " enabled", "areaEnabled")
            guard let enabled = request["enabled"]?.boolValue else { throw Abort(.badRequest) }
            try setComponentsEnabled(enabled, in: area, now: now)
            return
        }
        try request.fields(common + " installation generation", "membership")
        let key = try request.identifier("installation").uuidString
        guard let package = installed?[key], package.storageKey == key,
              request["generation"] == package.generation.map(CJ.id) else { throw Abort(.conflict) }
        let joined = components.areaMembers?[area]?.contains(key) == true
        switch request["action"]?.stringValue {
        case "join":
            guard !joined else { return }
            try registry.verifyContents(package)
            if let required = package.manifest.minAidesVersion, try !PackageContract.supports(required) {
                throw Abort(.conflict)
            }
            components.areaMembers?[area, default: []].append(key)
        case "leave":
            guard joined else { return }
            let ids = Set((bindings ?? []).filter { $0.area == area && $0.component == key }.map(\.id))
            detach(ids)
            bindings?.removeAll { ids.contains($0.id) }
            removeMember(key, from: area)
        default: throw Abort(.badRequest)
        }
    }

    private mutating func setComponentsEnabled(_ enabled: Bool, in area: UUID, now: Date) throws {
        guard enabled != componentsEnabled(area) else { return }
        if components.pausedAreas == nil { components.pausedAreas = [] }
        if enabled {
            components.pausedAreas?.remove(area)
        } else {
            components.pausedAreas?.insert(area)
            if components.areaEpochs == nil { components.areaEpochs = [:] }
            components.areaEpochs?[area] = UUID()
            let scoped = (bindings ?? []).filter { $0.area == area }
            cancelComponentReviews(Set(scoped.map(\.id)))
            // Retire open pages without changing any grant, connector dependency or enabled flag.
            for i in (bindings ?? []).indices {
                guard let b = bindings?[i], b.area == area, b.kind == .view || b.kind == .widget else { continue }
                bindings?[i].version += 1
            }
        }
        // Keep rule configuration and the deduplication ledger. Do not dispatch
        // old queued events, catch up missed dates or re-emit a dataset update.
        for (id, raw) in components.rules where raw["area"]?.uuid == area {
            var rule = try automation(raw)
            guard rule.enabled else { continue }
            rule.pending.removeAll()
            rule.notification?.reset(at:now)
            if rule.network == true {
                rule.clearSync()
                components.sync?[id] = nil
            }
            if rule.current != nil || rule.status == .queued { rule.status = .ready }
            rule.current = nil
            if enabled {
                if let schedule = rule.schedule {
                    rule.next = try AutomationRule.nextTime(schedule, zone: rule.timeZone, weekday: rule.weekday, after: now)
                }
                if let dataset = rule.dataset { rule.dataRevision = components.datasets[dataset]?.revision }
            }
            components.rules[id] = try .encoding(rule)
        }
    }
}
