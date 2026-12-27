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
        components.areaEpochs = components.areaEpochs?.filter { valid.contains($0.key) }
        components.memberEpochs = components.memberEpochs?.filter { valid.contains($0.key) }
        for (area, notices) in components.pauseMigrationNotices ?? [:] {
            let members = Set(components.areaMembers?[area] ?? [])
            let remaining = notices.filter { members.contains($0.key) }
            components.pauseMigrationNotices?[area] = remaining.isEmpty ? nil : remaining
        }
    }

    // Fail closed if an older backup is being loaded. Only the host
    // migration can clear the two legacy restrictions.
    func componentsEnabled(_ area: UUID) -> Bool {
        components.pausedAreas?.contains(area) != true
    }

    func componentPaused(_ key: String, in area: UUID) -> Bool {
        components.memberPauses?[area]?[key]?.paused == true
    }

    func componentMemberEpochs(in area: UUID) -> [String:UUID]? {
        guard let legacy = components.memberPauses?[area] else { return components.memberEpochs?[area] }
        var result = components.memberEpochs?[area] ?? [:]
        for (key, pause) in legacy { result[key] = pause.epoch }
        return result
    }

    func componentEpoch(_ key: String, in area: UUID) -> UUID? {
        components.memberPauses?[area]?[key]?.epoch ?? components.memberEpochs?[area]?[key] ?? components.areaEpochs?[area]
    }

    mutating func rotateComponentEpoch(_ key: String, in area: UUID) {
        if components.memberEpochs == nil { components.memberEpochs = [:] }
        components.memberEpochs?[area, default: [:]][key] = UUID()
    }

    func componentEpoch(_ binding: ComponentBinding) -> UUID? {
        componentEpoch(binding.component, in: binding.area)
    }

    func componentsAllowed(_ binding: ComponentBinding) -> Bool {
        guard app.areas.contains(where: { $0.id == binding.area }),
              installed?[binding.component]?.storageKey == binding.component,
              componentsEnabled(binding.area), !componentPaused(binding.component, in: binding.area),
              connectionEnabled(for: binding.id) else { return false }
        if let members = components.areaMembers { return members[binding.area]?.contains(binding.component) == true }
        return bindings?.contains { $0.id == binding.id && $0.area == binding.area && $0.component == binding.component } == true
    }

    func requireMember(_ key: String, in area: UUID) throws {
        try requireArea(area)
        guard componentsEnabled(area), !componentPaused(key, in: area), componentMembership[area]?.contains(key) == true else {
            throw Abort(.forbidden, reason: "Add the component to this Area before configuring it.")
        }
    }

    mutating func removeMember(_ key: String, from area: UUID) {
        components.memberPauses?[area]?[key] = nil
        if components.memberPauses?[area]?.isEmpty == true { components.memberPauses?[area] = nil }
        components.memberEpochs?[area]?[key] = nil
        if components.memberEpochs?[area]?.isEmpty == true { components.memberEpochs?[area] = nil }
        components.pauseMigrationNotices?[area]?[key] = nil
        if components.pauseMigrationNotices?[area]?.isEmpty == true { components.pauseMigrationNotices?[area] = nil }
        components.activationReceipts = components.activationReceipts?.filter {
            $0.value["result"]?["installation"]?.text != key || $0.value["result"]?["area"]?.uuid != area
        }
        components.areaMembers?[area]?.removeAll { $0 == key }
        if components.areaMembers?[area]?.isEmpty == true { components.areaMembers?[area] = nil }
    }

    mutating func cancelComponentReviews(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        revokeFileLocations(ids)
        for (task, turn) in context.mail where ids.contains(turn.binding) { discardMail(task) }
        for (id, row) in components.receipts where row["status"] == .string("waiting") &&
            (row["binding"]?.uuid.map(ids.contains) == true || row["page"]?.uuid.map(ids.contains) == true) {
            var tombstone = row.objectValue ?? [:]
            tombstone["status"] = .string("denied")
            for field in ["payload","summary","review"] { tombstone[field] = nil }
            components.receipts[id] = .object(tombstone)
        }
    }

    static func retiredComponentSwitchError() -> Abort {
        Abort(.conflict, reason: "Area and component pause switches have been retired. Update Aides to manage individual features.")
    }

    @discardableResult
    mutating func editAreaComponents(_ request: CJ, registry: ComponentRegistry, now: Date = .now) throws -> Set<UUID> {
        guard let workspaceID, request["workspaceID"]?.uuid == workspaceID else { throw Abort(.conflict) }
        let area = try request.identifier("area")
        try requireArea(area)
        migrateComponentMembership()
        let common = "action revision workspaceID area"
        if request["action"] == .string("areaEnabled") {
            try request.fields(common + " enabled", "areaEnabled")
            guard let enabled = request["enabled"]?.boolValue else { throw Abort(.badRequest) }
            return try setComponentsEnabled(enabled, in: area, now: now)
        }
        let changingMember = request["action"] == .string("componentEnabled")
        try request.fields(common + " installation generation" + (changingMember ? " enabled" : ""), "membership")
        let key = try request.identifier("installation").uuidString
        guard let package = installed?[key], package.storageKey == key,
              request["generation"] == package.generation.map(CJ.id) else { throw Abort(.conflict) }
        let joined = components.areaMembers?[area]?.contains(key) == true
        switch request["action"]?.stringValue {
        case "componentEnabled":
            guard joined, package.generation != nil, let enabled = request["enabled"]?.boolValue,
                  !enabled || componentsEnabled(area) else { throw Abort(.conflict) }
            if enabled {
                try registry.verifyContents(package)
                if let required = package.manifest.minAidesVersion, try !PackageContract.supports(required) {
                    throw Abort(.conflict)
                }
            }
            return try setComponentsEnabled(enabled, in: area, member: key, now: now)
        case "join":
            guard !joined else { return [] }
            try registry.verifyContents(package)
            if let required = package.manifest.minAidesVersion, try !PackageContract.supports(required) {
                throw Abort(.conflict)
            }
            components.areaMembers?[area, default: []].append(key)
        case "leave":
            guard joined else { return [] }
            let ids = Set((bindings ?? []).filter { $0.area == area && $0.component == key }.map(\.id))
            let revoked = detach(ids)
            bindings?.removeAll { ids.contains($0.id) }
            removeMember(key, from: area)
            // Source-selection tickets can predate a binding. Keep a fresh
            // fence while the installation exists, including after rejoin.
            rotateComponentEpoch(key, in: area)
            return revoked
        default: throw Abort(.badRequest)
        }
        return []
    }

    private mutating func setComponentsEnabled(_ enabled: Bool, in area: UUID, member: String? = nil,
                                               now: Date) throws -> Set<UUID> {
        if let member {
            guard enabled == componentPaused(member, in: area) else { return [] }
            if enabled {
                components.memberPauses?[area]?[member]?.paused = false
            } else {
                if components.memberPauses == nil { components.memberPauses = [:] }
                components.memberPauses?[area, default: [:]][member] = .init(paused: true, epoch: UUID())
            }
        } else {
            guard enabled != componentsEnabled(area) else { return [] }
            if enabled {
                components.pausedAreas?.remove(area)
            } else {
                if components.pausedAreas == nil { components.pausedAreas = [] }
                components.pausedAreas?.insert(area)
                if components.areaEpochs == nil { components.areaEpochs = [:] }
                components.areaEpochs?[area] = UUID()
                // The new Area epoch supersedes every prior per-member lease.
                // Keep the user's independent pauses across the Area toggle.
                if let previous = components.memberPauses?[area] {
                    components.memberPauses?[area] = previous.compactMapValues {
                        $0.paused ? .init(paused: true, epoch: UUID()) : nil
                    }
                }
            }
        }
        let ids = Set((bindings ?? []).filter { $0.area == area && (member == nil || $0.component == member) }.map(\.id))
        let retired = enabled ? [:] : try retireComponentPages(ids)
        let revoked: Set<UUID> = enabled ? [] : suspendComponentWork(ids, retired: retired)
        // Keep rule configuration and the deduplication ledger. Do not dispatch
        // old queued events, catch up missed dates or re-emit a dataset update.
        for (id, raw) in components.rules where raw["area"]?.uuid == area &&
            (member == nil || raw["binding"]?.uuid.map(ids.contains) == true) {
            var rule = try automation(raw)
            guard rule.enabled else { continue }
            rule.pending.removeAll()
            rule.notification?.reset(at:now)
            rule.notification?.since = Int(now.timeIntervalSince1970) + 1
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
        return revoked
    }

    /// A pause must retire open pages. Binding edits already rotate their
    /// own versions and must still match the reviewed generations.
    private mutating func retireComponentPages(_ ids: Set<UUID>) throws -> [UUID:ComponentBinding] {
        var retired = [UUID:ComponentBinding]()
        for i in (bindings ?? []).indices {
            guard let b = bindings?[i], ids.contains(b.id), b.kind == .view || b.kind == .widget else { continue }
            guard b.version < Int.max else { throw Abort(.conflict) }
            retired[b.id] = b
            bindings?[i].version += 1
        }
        return retired
    }

    mutating func suspendComponentWork(_ ids: Set<UUID>, retired: [UUID:ComponentBinding] = [:]) -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        var revoked = Set<UUID>()
        var waiting = Set<UUID>()
        for (id, row) in components.receipts where row["binding"]?.uuid.map(ids.contains) == true ||
            row["page"]?.uuid.map(ids.contains) == true {
            context.modelApprovals[id] = nil
            context.pageResults[id] = nil
            if row["status"] == .string("waiting"), let task = row["task"]?.uuid { waiting.insert(task) }
            // A remote effect may already have escaped. Do not claim cancellation.
            if row["status"] == .string("dispatching") || row["status"] == .string("unknown") {
                if row["source"] == .string("agent"), let task = row["task"]?.uuid { waiting.insert(task) }
                var receipt = row.objectValue ?? [:]
                receipt["status"] = .string("unknown")
                for key in ["payload","summary","review","evidence"] { receipt[key] = nil }
                if row["status"] == .string("dispatching") { revoked.insert(id) }
                // Only the read-only status may follow an otherwise unchanged
                // page after resume. Never update the original approval pin.
                if let pageID = row["page"]?.uuid, let page = retired[pageID],
                   let generation = page.generation, row["pageGeneration"] == .id(generation),
                   (row["statusPageVersion"] ?? row["pageVersion"]) == .int(page.version) {
                    receipt["statusPageVersion"] = .int(page.version + 1)
                }
                components.receipts[id] = .object(receipt)
            }
        }
        cancelComponentReviews(ids)
        // Drop temporary material against the new permissions in this transaction.
        pruneChatCards()
        if !context.appleReviews.isEmpty { pruneAppleReviews() }
        pruneServicePreviews()
        // A settings change also invalidates the client snapshot. Unlike
        // cancelReply this must not create a reply-only revision per task.
        guard !waiting.isEmpty else { return revoked }
        context.replyRevision = nil
        for index in runs.indices where waiting.contains(runs[index].id) {
            let run = runs[index]
            guard run.status == .waiting || run.status == .queued, run.error != "componentUnknown" else { continue }
            let uncertain = agentReceipts(run.id).contains {
                $0.1["status"] == .string("unknown") || $0.1["status"] == .string("dispatching")
            }
            if uncertain {
                transitionRun(at: index, to: .waiting)
                runs[index].error = "componentUnknown"
            } else {
                transitionRun(at: index, to: .cancelled)
            }
            runs[index].approvedCloud = false
            runs[index].updatedAt = .now
            discardChatAttachments(for: run.id)
        }
        return revoked
    }
}
