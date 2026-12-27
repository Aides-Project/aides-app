import AidesCore
import Foundation
import Vapor

/// Host-only facts. A missing slot can be proposed for creation. A broken or
/// revoked grant must instead be recovered or reviewed by its owner.
struct ComponentRepair {
    var issue: String?
    var slots: [String:CJ] = [:]
    var missing: [String] = []
}

extension ServerState {
    /// Validate a proposed resumption against a private projection. Only the
    /// reviewed binding and the exact same, already planned dependency may
    /// become active here. All other activeBinding checks still apply.
    func activationRepair(_ binding: ComponentBinding, resume: Bool,
                          restoringSources: Set<UUID> = []) -> ComponentRepair {
        var projected = self
        if resume, !binding.enabled {
            // A feature switch is not consent to resume cloud disclosure.
            guard !binding.eligible else { return .init(issue: "authorization") }
            guard let workspaceID, let installation = UUID(uuidString: binding.component),
                  let choice = components.activationChoices?.first(where: {
                      $0.matches(workspaceID, installation, binding.area, binding.kind, binding.entry)
                          && $0.binding == binding.id
                  }), !choice.enabled, !choice.removed, choice.requiresReview != true,
                  choice.disabledGeneration.map({ $0 == binding.generation }) ??
                    (choice.version == installed?[binding.component]?.manifest.version),
                  let index = bindings?.firstIndex(where: { $0.id == binding.id })
            else { return .init(issue: "bindingChanged") }
            projected.bindings?[index].enabled = true
        }
        if let source = components.settings[binding.id]?["connector"]?.uuid,
           restoringSources.contains(source), let index = bindings?.firstIndex(where: { $0.id == source }) {
            projected.bindings?[index].enabled = true
        }
        return projected.componentRepair(binding)
    }

    func componentRepair(_ binding: ComponentBinding) -> ComponentRepair {
        guard let current = bindings?.first(where: { $0.id == binding.id }),
              current.version == binding.version, current.generation == binding.generation,
              current.area == binding.area, current.component == binding.component,
              current.kind == binding.kind, current.entry == binding.entry,
              (0..<Int.max).contains(current.version),
              let package = installed?[current.component], package.storageKey == current.component,
              let entry = package.manifest.entries.first(where: { $0.0 == current.kind && $0.1.id == current.entry })?.1
        else { return .init(issue: "bindingChanged") }
        guard current.projects.isEmpty else { return .init(issue: "projectRestricted") }
        guard (try? requireMember(current.component, in: current.area)) != nil else { return .init(issue: "notMember") }
        let settings = components.settings[current.id] ?? .object([:])
        let definition = package.definition(current)
        guard current.enabled else {
            // An upgrade retires the old grant before the user reviews the
            // dataset migration. Surface that next step without re-enabling it.
            if current.kind == .connector, let definition,
               diagnoseSlots(current, settings: settings, definition: definition).issue == "datasetMigration" {
                return .init(issue: "datasetMigration")
            }
            return .init(issue: "disabled")
        }
        guard bindingInTime(current.id) else { return .init(issue: "expired") }
        guard (try? activeBinding(current.id)) != nil else { return .init(issue: "unavailable") }
        guard settings.objectValue != nil, definition != nil || current.kind == .skill else {
            return .init(issue: "configuration")
        }
        if let schema = definition?["configuration"],
           (try? ComponentSchema.check(settings["configuration"] ?? .object([:]), schema)) == nil {
            return .init(issue: "configuration")
        }
        if current.kind == .connector, let definition {
            return diagnoseSlots(current, settings: settings, definition: definition)
        }
        // Permit a stale connector version to be explicitly acknowledged, but
        // never treat a missing source as permission to switch to another one.
        if let source = settings["connector"] {
            let required = (entry.requires ?? []).filter { $0.hasPrefix("connector:") }
            let candidates = required.isEmpty ? (entry.optionalRequires ?? []) : required
            guard let id = source.uuid, let connector = try? activeBinding(id),
                  connector.area == current.area, connector.component == current.component,
                  connector.kind == .connector, connector.projects.isEmpty,
                  candidates.contains("connector:" + connector.entry) else { return .init(issue: "connectorChanged") }
            if let version = settings["connectorVersion"] {
                guard let n = version.intValue, n >= 0, n <= connector.version else {
                    return .init(issue: "connectorChanged")
                }
            }
        } else if settings["connectorVersion"] != nil {
            return .init(issue: "connectorChanged")
        }
        return .init()
    }

    private func diagnoseSlots(_ binding: ComponentBinding, settings: CJ, definition: CJ) -> ComponentRepair {
        let schemas = definition["datasets"]?.list ?? []
        let docs = definition["resources"]?.list.filter { $0["type"] == .string("documents") } ?? []
        let keys = (schemas + docs).compactMap { $0["id"]?.stringValue }
        var slots = [String:CJ]()
        if let saved = settings["slots"] {
            guard let grants = saved.objectValue else { return .init(issue: "datasetConflict") }
            // The old editor persisted an explicit empty map on "Revoke access".
            guard !grants.isEmpty || keys.isEmpty else { return .init(issue: "datasetPermission") }
            if let legacy = settings["dataset"] {
                guard let id = legacy.uuid, grants.values.contains(where: { $0["dataset"]?.uuid == id }) else {
                    return .init(issue: "datasetConflict")
                }
            }
            slots = grants
        } else if let legacy = settings["dataset"] {
            guard let id = legacy.uuid, let set = components.datasets[id] else { return .init(issue: "datasetMissing") }
            guard set.area == binding.area else { return .init(issue: "datasetOwnership") }
            guard set.copiesVerified != false else { return .init(issue: "datasetQuarantined") }
            guard let key = set.definition["id"]?.stringValue,
                  let spec = schemas.first(where: { $0["id"] == .string(key) }) else {
                return .init(issue: "datasetConflict")
            }
            guard set.definition == spec else { return .init(issue: schemaIssue(set, spec)) }
            // The old single-ID format exposed all columns but allowed writes
            // only to the manager. Never transfer ownership during repair.
            var grant: [String:CJ] = ["dataset": .id(id)]
            if set.manager?.uuidString == binding.component {
                grant["permissions"] = .array([.string("read"), .string("manage")])
            } else {
                var projection = [String:CJ]()
                for collection in spec["collections"]?.list ?? [] {
                    guard let name = collection["id"]?.stringValue,
                          let columns = collection["schema"]?["properties"]?.objectValue else {
                        return .init(issue: "datasetConflict")
                    }
                    projection[name] = .array(columns.keys.sorted().map(CJ.string))
                }
                grant["permissions"] = .array([.string("read")])
                grant["fields"] = .object(projection)
            }
            slots[key] = .object(grant)
        }

        if !docs.isEmpty, !slots.values.contains(where: { $0["dataset"]?.uuid == binding.id }),
           components.datasets[binding.id] != nil || documents?.contains(where: { $0.binding == binding.id }) == true {
            return .init(issue: "legacyDocuments")
        }
        for key in slots.keys.sorted() {
            guard let grant = slots[key], let id = grant["dataset"]?.uuid, let set = components.datasets[id] else {
                return .init(issue: "datasetMissing")
            }
            guard set.area == binding.area else { return .init(issue: "datasetOwnership") }
            guard set.copiesVerified != false else { return .init(issue: "datasetQuarantined") }
            if (try? checkSlot(grant, key: key, binding: binding, definition: definition)) == nil {
                if let spec = schemas.first(where: { $0["id"] == .string(key) }), spec != set.definition {
                    return .init(issue: schemaIssue(set, spec))
                }
                return .init(issue: "datasetPermission")
            }
        }
        return .init(slots: slots, missing: keys.filter { slots[$0] == nil })
    }

    private func schemaIssue(_ set: ComponentDataset, _ spec: CJ) -> String {
        guard set.definition["id"] == spec["id"], let version = set.definition["version"]?.intValue,
              spec["migration"]?["from"]?.intValue == version else { return "datasetConflict" }
        return "datasetMigration"
    }

    /// Called only with a server-recomputed, confirmed row inside the activation
    /// transaction. The desktop never supplies the settings used for this edit.
    mutating func repairBinding(_ row: CJ, area: UUID, installation: UUID, connector: UUID?,
                                slots: [String:CJ]?, registry: ComponentRegistry, device: UUID,
                                revoke: (Set<UUID>) -> Void = { _ in }) throws -> ComponentBinding {
        try requirePairedDevice(device)
        let id = try row.identifier("binding")
        guard row["status"] == .string("ready"), let old = bindings?.first(where: { $0.id == id }),
              old.area == area, old.component == installation.uuidString, row["version"]?.intValue == old.version,
              row["entry"] == .string(old.entry), row["kind"] == .string(old.kind.rawValue) else { throw Abort(.conflict) }
        let check = activationRepair(old, resume: row["restoring"] == .bool(true))
        guard check.issue == nil else { throw Abort(.conflict) }
        let prior = components.settings[id]?.objectValue ?? [:]
        var raw = prior
        if old.kind == .connector {
            guard connector == nil else { throw Abort(.conflict) }
            let operations = try row.packageArray("operations", "repair")
            guard Set(operations).count == operations.count else { throw Abort(.conflict) }
            if Set(operations) != Set(prior["operations"]?.strings ?? []) {
                raw["operations"] = .array(operations.map(CJ.string))
            }
            var merged = check.slots
            for (key, grant) in slots ?? [:] {
                if let existing = merged[key] {
                    guard existing["dataset"] == grant["dataset"],
                          Set(existing["permissions"]?.strings ?? []) == Set(grant["permissions"]?.strings ?? []),
                          grant["fields"] == nil || existing["fields"] == grant["fields"] else { throw Abort(.conflict) }
                } else {
                    guard check.missing.contains(key) else { throw Abort(.conflict) }
                    merged[key] = grant
                }
            }
            if merged != check.slots { raw["slots"] = .object(merged) }
        } else {
            guard slots?.isEmpty != false else { throw Abort(.conflict) }
            if let connector {
                guard prior["connector"] == nil || prior["connector"]?.uuid == connector,
                      let source = try? activeBinding(connector), source.kind == .connector, source.projects.isEmpty,
                      source.component == old.component, source.area == area,
                      row["connector"] == .string(source.entry) else { throw Abort(.conflict) }
                raw["connector"] = .id(connector)
                if old.kind == .view || old.kind == .widget {
                    raw["connectorVersion"] = .int(source.version)
                }
            } else if prior["connector"] != nil || row["connector"]?.stringValue != nil {
                throw Abort(.conflict)
            }
        }
        guard !old.enabled || raw != prior else { return old }

        // Source proofs and version-bound grants need their own re-selection
        // flow. Do not round-trip internal fields through editable settings.
        let preserved: Set<String> = ["name","operations","connection","resources","dataset","configuration",
                                      "connector","connectorVersion","size","order","expires","timeZone","slots"]
        // saveBinding revalidates retained host grants and narrows data uses
        // on scope expansion. Never submit these as new user choices.
        for key in ["apple","fileGrants","directoryID","directoryTarget","mcpPins","dataPurposes","resourcePurposes"] {
            raw[key] = nil
        }
        guard Set(raw.keys).isSubset(of: preserved) else { throw Abort(.conflict) }
        raw["id"] = .id(id)
        raw["version"] = .int(old.version)
        raw["area"] = .id(area)
        raw["installation"] = .id(installation)
        raw["entry"] = .string(old.entry)
        raw["kind"] = .string(old.kind.rawValue)
        raw["enabled"] = .bool(true)
        raw["manual"] = .bool(old.manual)
        raw["eligible"] = .bool(old.eligible)
        raw["projects"] = .array(old.projects.map(CJ.id))
        revoke(try suspendComponentWork([id], retirePages: false))
        try saveBinding(.object(raw), registry: registry, device: device)
        guard let saved = bindings?.first(where: { $0.id == id }), saved.version == old.version + 1,
              saved.generation != old.generation, saved.enabled, saved.projects == old.projects,
              saved.eligible == old.eligible, saved.manual == old.manual else { throw Abort(.conflict) }
        return saved
    }
}
