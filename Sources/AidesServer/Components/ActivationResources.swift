import AidesCore
import Foundation
import Vapor

extension ActivationPlanner {
    private func readProjection(_ spec: CJ) throws -> CJ {
        var fields = [String:CJ]()
        for collection in spec["collections"]?.list ?? [] {
            let schema = collection["schema"]
            let properties = schema?["properties"]?.objectValue ?? [:]
            let scalar = properties.filter { !["object", "array"].contains($0.value["type"]?.text ?? "") }
            fields[try collection.field("id")] = .array(scalar.keys.sorted().map(CJ.string))
        }
        let projection = CJ.object(fields)
        let empty = ComponentDataset(area: area, name: "", definition: spec)
        try empty.checkProjection(projection, for: spec)
        return projection
    }

    /// Resolve only local, owner-scoped slots. An unselected dataset, even
    /// one exact match, is not consent to attach that user's existing data.
    func localResources(entry: ComponentEntry, binding: ComponentBinding, definition: CJ, previous: ComponentRepair?,
                        effective: inout Set<String>, pending: inout [String:String]) throws -> [CJ] {
        let documents = (definition["resources"]?.list ?? []).filter { $0["type"] == .string("documents") }
        let schemas = definition["datasets"]?.list ?? []
        let choices = intent["datasets"]?[entry.id]?.objectValue ?? [:]
        var names = Set(state.components.datasets.values.filter { $0.area == area }.map(\.name))
        var result = [CJ]()
        var required = [String:[CJ]]()
        for op in definition["operations"]?.list ?? [] {
            guard let id = op["id"]?.stringValue, effective.contains(id),
                  let execution = op["execution"], execution["adapter"] == .string("storage") else { continue }
            let specs = execution["action"] == .string("documents") ? documents : schemas
            guard let key = execution["slot"]?.stringValue ?? (specs.count == 1 ? specs.first?["id"]?.stringValue : nil),
                  specs.contains(where: { $0["id"] == .string(key) }) else {
                effective.remove(id)
                pending[id] = "datasetConflict"
                continue
            }
            required[key, default: []].append(op)
        }
        for spec in schemas + documents {
            let key = try spec.field("id")
            let isDocument = spec["type"] == .string("documents")
            let old = previous?.slots[key]
            let needs = required[key] ?? []
            // An independent document collection can also be referenced by
            // a page's document picker without a document-query operation.
            guard !needs.isEmpty || old != nil || (isDocument && !effective.isEmpty) else { continue }
            let selection = choices[key]
            var fields: [String:CJ] = ["key": .string(key), "type": .string(isDocument ? "documents" : "dataset")]
            if !isDocument { fields["schema"] = .string(key) }
            let defaults = isDocument ? ["list", "search", "read", "reference", "manage"] : ["read", "manage"]
            var permissions = defaults
            // A new read-only setup must not implicitly request managed
            // writes. Previously confirmed grants retain their exact scope.
            let writes = needs.contains { ["commit", "delete"].contains($0["execution"]?["action"]?.text ?? "") }
            if old == nil && !isDocument && !writes && selection?["fields"] == nil {
                permissions = ["read"]
                fields["fields"] = try readProjection(spec)
            }
            if let selection {
                try selection.fields("id revision fields", "dataset")
                guard old == nil, let id = selection["id"]?.uuid, let set = state.components.datasets[id],
                      selection["revision"] == .int(set.revision), set.area == area,
                      set.copiesVerified != false, (set.definition == ComponentDataset.documents) == isDocument else {
                    throw Abort(.conflict)
                }
                if selection["fields"] != nil {
                    guard !isDocument, let projection = selection["fields"]?.objectValue,
                          projection.values.allSatisfy({ Set($0.strings).count == $0.list.count }) else {
                        throw Abort(.badRequest)
                    }
                    permissions = ["read"]
                    fields["fields"] = selection["fields"]
                } else if isDocument && set.manager != installation {
                    permissions = ["list", "search", "read"]
                } else if !isDocument && (set.manager != installation || set.definition != spec) {
                    // Reading a projection of a different dataset needs
                    // explicit fields, even when no write op was selected.
                    throw Abort(.forbidden)
                }
                var grant: [String:CJ] = ["dataset": .id(id), "permissions": .array(permissions.map(CJ.string))]
                grant["fields"] = fields["fields"]
                _ = try state.checkSlot(.object(grant), key: key, binding: binding, definition: definition)
                fields["id"] = .id(id)
            } else if let old {
                permissions = old["permissions"]?.strings ?? []
                fields["fields"] = old["fields"]
                fields["id"] = old["dataset"]
            }
            if let id = fields["id"]?.uuid, let set = state.components.datasets[id] {
                fields["name"] = .string(set.name)
                fields["revision"] = .int(set.revision)
                fields["create"] = .bool(false)
            } else {
                let base = String((spec["name"]?.stringValue ?? entry.name).prefix(95))
                var name = base
                var suffix = 2
                while names.contains(name) {
                    name = base + " " + String(suffix)
                    suffix += 1
                }
                names.insert(name)
                fields["name"] = .string(name)
                fields["create"] = .bool(true)
            }
            fields["permissions"] = .array(permissions.map(CJ.string))
            for op in needs {
                guard let id = op["id"]?.stringValue, let execution = op["execution"] else { continue }
                let write = ["commit", "delete"].contains(execution["action"]?.text ?? "")
                let projected = fields["fields"]
                let collection = execution["collection"]?.text ?? ""
                if (write && !permissions.contains("manage")) ||
                    (projected != nil && projected?[collection] == nil) ||
                    (isDocument && !permissions.contains("read")) {
                    effective.remove(id)
                    pending[id] = "datasetPermission"
                }
            }
            result.append(.object(fields))
        }
        let planned = Set(result.compactMap { $0["key"]?.stringValue })
        guard Set(choices.keys).isSubset(of: planned) else { throw Abort(.badRequest) }
        return result
    }
}
