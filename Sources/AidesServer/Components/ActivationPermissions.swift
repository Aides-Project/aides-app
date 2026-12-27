import AidesCore
import Foundation
import Vapor

extension ActivationPlanner {
    /// Keep eligibility per caller. In particular, being able to read from a
    /// View is not permission for a script, a widget or the agent to read.
    private func callers(_ operation: CJ) -> [String] {
        (operation["availability"]?.strings ?? []).filter { OperationEligibility.permits(operation, $0) }
    }

    func options(_ definition: CJ, selected: Set<String>, effective: Set<String>, pending: [String:String]) -> CJ {
        .array((definition["operations"]?.list ?? []).compactMap { op -> CJ? in
            guard let id = op["id"]?.stringValue else { return nil }
            var item: [String:CJ] = ["id": .string(id), "name": op["name"] ?? .string(id),
                                     "effects": op["effects"] ?? .array([]),
                                     "availability": .array(callers(op).map(CJ.string)),
                                     "selected": .bool(selected.contains(id)), "available": .bool(effective.contains(id))]
            item["reason"] = pending[id].map(CJ.string)
            return .object(item)
        })
    }

    func connector(_ base: [String:CJ], entry: ComponentEntry, definition: CJ, existing: ComponentBinding?,
                   choice: ActivationChoice?, previous: ComponentRepair?) throws -> CJ {
        var row = base
        let operations = definition["operations"]?.list ?? []
        let declared = Set(operations.compactMap { $0["id"]?.stringValue })
        let settings = existing.flatMap { state.components.settings[$0.id] }
        let prior = Set(settings?["operations"]?.strings ?? [])
        let requested = intent["operations"]?[entry.id]?.strings
        let explicit = requested != nil
        let binding = existing ?? ComponentBinding(area: area, component: package.storageKey, kind: .connector, entry: entry.id)
        var pending = [String:String]()
        var selected: Set<String>
        if let requested {
            selected = Set(requested)
            guard selected.isSubset(of: declared) else { throw Abort(.badRequest) }
        } else if let choice {
            let current = try ActivationChoice.signatures(definition, package: package)
            selected = choice.selected.intersection(declared)
            for id in declared where choice.reviewed[id] != current[id] {
                selected.remove(id)
                pending[id] = "definitionChanged"
            }
        } else if existing != nil {
            // An empty legacy grant is ambiguous. Offer the full delta only
            // upon deliberate review. Never guess why a subset was granted.
            selected = prior.isEmpty && repair ? declared : prior.intersection(declared)
        } else {
            selected = declared
        }
        row["selected"] = .array(selected.sorted().map(CJ.string))
        if selected.isEmpty {
            row["options"] = options(definition, selected: [], effective: [], pending: pending)
            row["operations"] = .array([])
            if !explicit && (choice == nil || !pending.isEmpty) {
                return status(row, "review", pending.isEmpty ? "unreviewed" : "definitionChanged")
            }
            if explicit && existing != nil { row["shouldDisable"] = .bool(true) }
            return status(row, "disabled", "disabled")
        }
        let source = try state.activationSource(request, device: device, package: package, entry: entry.id,
                                                definition: definition, existing: existing, operations: selected)
        var effective = selected.intersection(source?["operations"]?.strings ?? Array(selected))
        for id in selected.subtracting(effective) {
            pending[id] = source?["reasons"]?[id]?.text ?? source?["reason"]?.text ?? "authorization"
        }
        if let awaiting = source?["pendingOperations"] { row["pendingOperations"] = awaiting }
        for op in operations where callers(op).isEmpty {
            if let id = op["id"]?.stringValue {
                effective.remove(id)
                pending[id] = "caller"
            }
        }

        let resources = try localResources(entry: entry, binding: binding, definition: definition, previous: previous,
                                           effective: &effective, pending: &pending)
        // Remove dependent operations to a fixed point, without touching the
        // user's preference. The GitHub adapter permits partial inspections.
        var changed = true
        while changed {
            changed = false
            let scripts = Set(operations.compactMap { op -> String? in
                guard let id = op["id"]?.stringValue, effective.contains(id),
                      OperationEligibility.permits(op, "script") else { return nil }
                return id
            })
            for op in operations {
                guard let id = op["id"]?.stringValue, effective.contains(id) else { continue }
                let reads = GitHubInspection.dependencies(op, binding: binding, package: package, eligible: scripts.contains)
                let proposes = op["execution"]?["proposes"]?.stringValue
                if !reads || (proposes.map { !effective.contains($0) } ?? false) {
                    effective.remove(id)
                    pending[id] = "dependency"
                    changed = true
                }
            }
        }
        row["options"] = options(definition, selected: selected, effective: effective, pending: pending)
        row["operations"] = .array(effective.sorted().map(CJ.string))
        row["resources"] = .array(resources.map { resource in
            guard !LocalDatasetUse.sensitive(package), existing == nil, base["history"] == .string("first"),
                  resource["create"] == .bool(true), resource["type"] == .string("dataset"),
                  let slot = resource["key"]?.stringValue,
                  intent["sources"]?[entry.id] == nil, intent["datasets"]?[entry.id] == nil,
                  operations.contains(where: { operation in
                      guard let name = operation["id"]?.stringValue, effective.contains(name),
                            ComponentDataset.permitsOrdinaryLookup(operation) else { return false }
                      return operation["execution"]?["slot"]?.stringValue.map { $0 == slot }
                          ?? (definition["datasets"]?.list.count == 1)
                  }) else { return resource }
            var fields = resource.objectValue ?? [:]
            fields["ordinaryRecordLookup"] = .bool(true)
            return .object(fields)
        })
        if effective.isEmpty {
            let reduced = existing?.enabled == true ? !prior.isSubset(of: selected) :
                choice?.suspendedSelection == true && selected.isStrictSubset(of: choice?.selected ?? [])
            if explicit && reduced && intent["sources"]?[entry.id] == nil {
                // A remaining selection may itself depend on the revoked
                // operation. Retire the live grant, retain those selections.
                row["shouldDisable"] = .bool(true)
                let reason = source?["reason"]?.stringValue ?? selected.sorted().compactMap { pending[$0] }.first
                return status(row, "unavailable", reason ?? "dependency")
            }
            if let source, source["status"] != .string("ready") {
                return status(row, source["status"]?.text ?? "needsChoice", source["reason"]?.text ?? "authorization")
            }
            return status(row, "unavailable", pending.keys.sorted().compactMap { pending[$0] }.first ?? "operation")
        }
        if let existing {
            // A version-bound proof cannot be copied into a new revision.
            // Ask for the original source review before claiming readiness.
            let changes = !existing.enabled || prior != effective
            let retainsApple = AppleSourceScope.operations(definition).contains {
                effective.contains($0["id"]?.text ?? "")
            }
            let needsProof = settings?["githubRepository"] != nil || retainsApple ||
                entry.id == GoogleDrivePurpose.view.rawValue || GoogleOfficeFile(rawValue: entry.id) != nil ||
                (entry.id == "dropbox" && !existing.enabled)
            let cloudExpansion = existing.eligible && !effective.isSubset(of: prior)
            if changes && intent["sources"]?[entry.id] == nil && (needsProof || cloudExpansion) {
                for id in effective { pending[id] = "authorization" }
                row["options"] = options(definition, selected: selected, effective: [], pending: pending)
                row["pendingOperations"] = .array(selected.sorted().map(CJ.string))
                row["operations"] = .array([])
                return status(row, "review", "authorization")
            }
            let creating = resources.contains { $0["create"] == .bool(true) }
            let selecting = intent["datasets"]?[entry.id] != nil || intent["sources"]?[entry.id] != nil
            if creating && !repair { return status(row, "review", "missingDataset") }
            if editingFeatures && !explicit && !selecting && (creating || changes) {
                return status(row, "review", "permissionsChanged")
            }
            if !explicit && !prior.isSubset(of: effective) {
                return status(row, "review", "permissionsChanged")
            }
            if !creating && !selecting && prior == effective { row["unchanged"] = .bool(true) }
        }
        return status(row, "ready", source?["reason"]?.stringValue)
    }
}
