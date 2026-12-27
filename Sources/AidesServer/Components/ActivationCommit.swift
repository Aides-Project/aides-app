import AidesCore
import Foundation
import Vapor

extension ServerState {
    /// Only host-computed rows enter this transaction. A partial external setup
    /// commits the independent rows and the membership, never speculative grants.
    mutating func commitActivation(_ tx: ActivationTransaction, preview: CJ, registry: ComponentRegistry,
                                   proof: GitHubSelection?, revoke: (Set<UUID>) -> Void = { _ in }) throws -> CJ {
        let key = tx.installation.uuidString
        try beginContextEdit(tx.revision, device: tx.device)
        let revoked = try editAreaComponents(.object([
            "action":.string("join"), "workspaceID":.id(tx.workspace), "area":.id(tx.area),
            "installation":.id(tx.installation), "generation":.id(tx.generation)
        ]), registry: registry)
        if !revoked.isEmpty { revoke(revoked) }
        try requireMember(key, in: tx.area)
        try ActivationTransaction.checkpoint("membership")

        let rows = preview["entries"]?.list ?? []
        var connectors = [String:UUID]()
        var changes = [CJ](), pending = [CJ](), created = [UUID](), widgets = [UUID]()
        var updated = [(CJ,ComponentBinding)]()
        for kind in [EntryKind.connector, .view, .widget, .skill] {
            for row in rows where row["kind"] == .string(kind.rawValue) {
                let entry = try row.field("entry")
                let ready = row["status"] == .string("ready")
                if !ready || row["pendingOperations"]?.list.isEmpty == false {
                    var notice: [String:CJ] = ["kind":.string(kind.rawValue),"entry":.string(entry)]
                    notice["status"] = ready ? .string("needsChoice") : row["status"]
                    notice["reason"] = row["reason"]
                    pending.append(.object(notice))
                }
                let binding: ComponentBinding
                if ready {
                    let slots = try activationSlots(row, tx:tx, registry:registry, created:&created)
                    var connector: UUID?
                    if let source = row["connector"]?.stringValue {
                        guard let id = connectors[source] else { throw Abort(.conflict) }
                        connector = id
                    }
                    binding = try activateEntry(row, kind:kind, entry:entry, tx:tx, connector:connector,
                                                slots:slots, registry:registry, proof:proof, revoke:revoke)
                    if kind == .connector { connectors[entry] = binding.id }
                    if kind == .widget && row["binding"] == nil { widgets.append(binding.id) }
                    updated.append((row,binding))
                } else if row["shouldDisable"] == .bool(true) {
                    binding = try disableForActivation(row, tx:tx, kind:kind, entry:entry, revoke:revoke)
                } else { continue }
                let change = !ready ? "disabled" : row["binding"] == nil ? "created" :
                    row["version"]?.intValue == binding.version ? "unchanged" : "updated"
                changes.append(.object([
                    "kind":.string(kind.rawValue), "entry":.string(entry), "id":.id(binding.id),
                    "version":.int(binding.version), "change":.string(change)
                ]))
                try ActivationTransaction.checkpoint(kind.rawValue)
            }
        }
        for (row,binding) in updated {
            try verifyActivation(row, binding:binding, tx:tx)
            if binding.kind == .connector, row["binding"] == nil {
                try initializeOrdinaryRecordLookup(row, binding: binding, created: Set(created))
            }
        }
        try initializeActivationWidgets(widgets)
        try ActivationTransaction.checkpoint("layout")
        try recordActivation(tx.request, preview:preview)
        try ActivationTransaction.checkpoint("preferences")
        guard contextRevision == tx.revision + 1 else { throw Abort(.conflict) }
        let result = CJ.object([
            "activationVersion":.int(1), "requestID":.id(tx.id), "revision":.int(tx.revision + 1),
            "workspaceID":.id(tx.workspace), "area":.id(tx.area),
            "installation":.id(tx.installation), "generation":.id(tx.generation),
            "bindings":.array(changes), "datasets":.array(created.map(CJ.id)), "pending":.array(pending)
        ])
        tx.persist(result, in:&self)
        try ActivationTransaction.checkpoint("receipt")
        revise()
        return result
    }

    private mutating func activationSlots(_ row: CJ, tx: ActivationTransaction, registry: ComponentRegistry,
                                          created: inout [UUID]) throws -> [String:CJ] {
        var slots = [String:CJ]()
        for resource in row["resources"]?.list ?? [] {
            let key = try resource.field("key")
            let id: UUID
            guard slots[key] == nil, let permissions = resource["permissions"] else { throw Abort(.conflict) }
            if resource["create"] == .bool(true) {
                let documents = resource["type"] == .string("documents")
                let input = CJ.object([
                    "action":.string(documents ? "createCollection" : "createDataset"),
                    "workspaceID":.id(tx.workspace), "area":.id(tx.area),
                    "installation":.id(tx.installation), "entry":.string(try row.field("entry")),
                    "schema":.string(key), "name":.string(try resource.field("name"))
                ])
                id = try editDataset(input, in:registry).identifier("dataset")
                if documents {
                    // Only the newly created, empty collection can acquire a
                    // manager here. Never claim a pre-existing collection.
                    components.datasets[id]?.source = tx.installation
                    if permissions.strings.contains("manage") { components.datasets[id]?.manager = tx.installation }
                }
                created.append(id)
                try ActivationTransaction.checkpoint("dataset")
            } else {
                id = try resource.identifier("id")
                guard let set = components.datasets[id], set.area == tx.area, set.copiesVerified != false,
                      set.revision == resource["revision"]?.intValue else { throw Abort(.conflict) }
            }
            var grant: [String:CJ] = ["dataset":.id(id),"permissions":permissions]
            grant["fields"] = resource["fields"]
            slots[key] = .object(grant)
        }
        return slots
    }

    private mutating func activateEntry(_ row: CJ, kind: EntryKind, entry: String, tx: ActivationTransaction,
                                        connector: UUID?, slots: [String:CJ], registry: ComponentRegistry,
                                        proof: GitHubSelection?, revoke: (Set<UUID>) -> Void) throws -> ComponentBinding {
        let intent = tx.request["intent"]
        let source = kind == .connector && intent?["sources"]?[entry] != nil
        if row["binding"] != nil && !source {
            return try repairBinding(row, area:tx.area, installation:tx.installation, connector:connector,
                                     slots:slots, registry:registry, device:tx.device, revoke:revoke)
        }
        var fields: [String:CJ] = [
            "kind":.string(kind.rawValue), "entry":.string(entry), "area":.id(tx.area),
            "installation":.id(tx.installation), "enabled":.bool(true), "manual":.bool(kind == .skill),
            "projects":.array([]), "eligible":.bool(false)
        ]
        fields["id"] = row["binding"]
        fields["version"] = row["version"]
        fields["connector"] = connector.map(CJ.id)
        if row["binding"] == nil {
            fields["configuration"] = intent?["configurations"]?[kind.rawValue + ":" + entry]
            if kind == .connector { fields["timeZone"] = intent?["timeZone"] }
        }
        let raw: CJ
        if kind == .connector {
            fields["operations"] = row["operations"]
            if !slots.isEmpty { fields["slots"] = .object(slots) }
            raw = try activationBinding(.object(fields), request:tx.request, device:tx.device, registry:registry)
        } else { raw = .object(fields) }
        if let prior = row["binding"]?.uuid { revoke(suspendComponentWork([prior])) }
        let id = try saveBinding(raw, registry:registry, device:tx.device, github:proof)
        guard row["binding"] == nil || row["binding"]?.uuid == id else { throw Abort(.conflict) }
        return try activeBinding(id)
    }

    /// Revocations must work without renewing or presenting a resource ticket.
    /// Keep scoped settings for repair, but revoke old reviews and identities.
    private mutating func disableForActivation(_ row: CJ, tx: ActivationTransaction,
                                               kind: EntryKind, entry: String,
                                               revoke: (Set<UUID>) -> Void) throws -> ComponentBinding {
        guard let id = row["binding"]?.uuid, var binding = bindings?.first(where: { $0.id == id }),
              binding.version == row["version"]?.intValue, binding.area == tx.area,
              binding.component == tx.installation.uuidString, binding.kind == kind, binding.entry == entry,
              binding.projects.isEmpty else { throw Abort(.conflict) }
        if !binding.enabled {
            // Clearing the last suspended preference still rotates the version
            // so another client cannot replay a previous selection.
            guard kind == .connector, components.activationChoices?.contains(where: {
                $0.binding == id && $0.disabledGeneration == binding.generation && $0.suspendedSelection == true
            }) == true else { throw Abort(.conflict) }
        }
        revoke(suspendComponentWork([id]))
        binding.enabled = false
        if kind == .connector, var settings = components.settings[id]?.objectValue {
            settings["operations"] = .array([])
            if settings["apple"] != nil {
                settings["resources"] = .array(AppleSourceGrant.ordinaryResources(.object(settings)).map(CJ.string))
                settings["apple"] = nil
            }
            components.settings[id] = .object(settings)
        }
        try bind(binding)
        guard let disabled = bindings?.first(where: { $0.id == id && !$0.enabled }) else { throw Abort(.conflict) }
        return disabled
    }

    private func verifyActivation(_ row: CJ, binding: ComponentBinding, tx: ActivationTransaction) throws {
        let current = try activeBinding(binding.id)
        guard current.version == binding.version, current.area == tx.area, current.projects.isEmpty,
              current.component == tx.installation.uuidString, current.kind.rawValue == row["kind"]?.text,
              current.entry == row["entry"]?.text, let package = installed?[current.component],
              package.generation == tx.generation else { throw Abort(.conflict) }
        if current.kind == .skill {
            if let entry = row["connector"]?.stringValue {
                guard let id = components.settings[current.id]?["connector"]?.uuid else { throw Abort(.conflict) }
                let source = try activeBinding(id)
                guard source.kind == .connector, source.area == current.area,
                      source.component == current.component, source.entry == entry,
                      source.projects.isEmpty else { throw Abort(.conflict) }
            }
            return
        }
        guard let definition = package.definition(current), let settings = components.settings[current.id]
        else { throw Abort(.conflict) }
        if let schema = definition["configuration"] {
            try ComponentSchema.check(settings["configuration"] ?? .object([:]), schema)
        }
        if current.kind != .connector {
            try checkPageDependencies(current, definition:definition)
            if let connector = row["connector"]?.stringValue {
                let source = try pageConnector(current)
                guard source.entry == connector, let body = package.definition(source) else { throw Abort(.conflict) }
                let active = Set(components.settings[source.id]?["operations"]?.strings ?? [])
                let permitted = Set((body["operations"]?.list ?? []).compactMap { op -> String? in
                    guard let id = op["id"]?.stringValue, active.contains(id),
                          OperationEligibility.permits(op, current.kind.rawValue) else { return nil }
                    return id
                })
                guard package.activationReadsAvailable(definition, kind: current.kind, entry: current.entry,
                                                       connector: source.entry, permitted: permitted)
                else { throw Abort(.conflict) }
            }
            return
        }
        try verifyConnectorAccess(current, requested: Set(row["operations"]?.strings ?? []))
    }

    /// The activation plan and the explicit additional-source editor must
    /// both validate the redeemed grants before their transaction commits.
    func verifyConnectorAccess(_ current: ComponentBinding, requested: Set<String>) throws {
        guard current.kind == .connector, let package = installed?[current.component],
              let definition = package.definition(current), let settings = components.settings[current.id]
        else { throw Abort(.conflict) }
        let allowed = Set(settings["operations"]?.strings ?? [])
        guard allowed == requested else { throw Abort(.conflict) }
        for (key,slot) in settings["slots"]?.objectValue ?? [:] {
            _ = try checkSlot(slot, key:key, binding:current, definition:definition)
        }
        for name in allowed {
            guard let op = definition["operations"]?.list.first(where: { $0["id"] == .string(name) }),
                  let execution = op["execution"] else { throw Abort(.conflict) }
            if execution["adapter"] == .string("storage") {
                _ = try storageAccess(current, execution:execution)
            }
            if execution["adapter"] == .string("javascript") {
                let reads = GitHubInspection.dependencies(op, binding:current, package:package) { child in
                    allowed.contains(child) && definition["operations"]?.list.contains(where: {
                        $0["id"] == .string(child) && OperationEligibility.permits($0, "script")
                    }) == true
                }
                guard reads, execution["proposes"]?.stringValue.map(allowed.contains) ?? true
                else { throw Abort(.conflict) }
            }
        }
        try verifyActivationSource(current)
    }
}
