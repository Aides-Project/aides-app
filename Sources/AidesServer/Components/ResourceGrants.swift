import Foundation
import AidesCore

extension ComponentDataset {
    /// Managers need exact schemas. A reader may bind a compatible subset of
    /// columns. Never relax the required type, format, scale or nullability.
    func checkProjection(_ fields:CJ?, for spec:CJ) throws {
        let invalid = ComponentAdapterError.denied
        guard let projection = fields?.objectValue, !projection.isEmpty else { throw invalid }
        let expected = spec["collections"]?.list ?? []
        for (collection,values) in projection {
            guard let requested = expected.first(where:{ $0["id"]?.text == collection })?["schema"],
                  let source = definition["collections"]?.list.first(where:{ $0["id"]?.text == collection })?["schema"],
                  !values.strings.isEmpty, values.strings.count == values.list.count else { throw invalid }
            let keys = Set(values.strings)
            for name in Set(requested["required"]?.strings ?? []).union(keys) {
                guard keys.contains(name), let property = requested["properties"]?[name],
                      let original = source["properties"]?[name],
                      ["type","format","scale","enum","minLength","maxLength","minimum","maximum"].allSatisfy({ original[$0] == property[$0] }),
                      !["object","array"].contains(property["type"]?.text ?? ""),
                      requested["required"]?.strings.contains(name) != true || source["required"]?.strings.contains(name) == true
                else { throw StorageError("Missing or incompatible field: " + collection + "." + name) }
            }
        }
    }
}

extension ServerState {
    static func datasetIDs(_ settings:CJ?) -> Set<UUID> {
        var ids = Set(settings?["slots"]?.objectValue?.values.compactMap { $0["dataset"]?.uuid } ?? [])
        if let id = settings?["dataset"]?.uuid { ids.insert(id) }
        return ids
    }

    func datasetRevisions(_ binding:ComponentBinding) throws -> [String:Int] {
        var result = [String:Int]()
        for id in Self.datasetIDs(components.settings[binding.id]) {
            guard let dataset = components.datasets[id], dataset.area == binding.area else { throw ComponentAdapterError.denied }
            result[id.uuidString] = dataset.revision
        }
        return result
    }

    func checkSlot(_ grant:CJ, key:String, binding:ComponentBinding, definition:CJ) throws -> ComponentDataset {
        let invalid = ComponentAdapterError.denied
        guard let id = grant["dataset"]?.uuid, let set = components.datasets[id], set.area == binding.area, set.copiesVerified != false,
              let permissions = grant["permissions"]?.strings, !permissions.isEmpty,
              grant["permissions"]?.list.count == permissions.count else { throw invalid }
        if set.definition == ComponentDataset.documents {
            guard definition["resources"]?.list.contains(where:{ $0["type"]?.text == "documents" && $0["id"]?.text == key }) == true,
                  Set(permissions).isSubset(of:["manage","list","search","read","reference","outbound"]),
                  !permissions.contains("manage") || set.manager?.uuidString == binding.component else { throw invalid }
        } else {
            guard let spec = definition["datasets"]?.list.first(where:{ $0["id"]?.text == key }),
                  Set(permissions).isSubset(of:["manage","read"]), permissions.contains("read") else { throw invalid }
            if permissions.contains("manage") {
                guard grant["fields"] == nil, set.manager?.uuidString == binding.component, set.definition == spec else { throw invalid }
            } else { try set.checkProjection(grant["fields"],for:spec) }
        }
        return set
    }

    func storageAccess(_ binding:ComponentBinding, execution:CJ) throws -> (dataset:ComponentDataset, projection:Set<String>?) {
        let invalid = ComponentAdapterError.denied
        let active = try activeBinding(binding.id)
        guard active.version == binding.version, active.generation == binding.generation, active.kind == .connector,
              active.area == binding.area, active.component == binding.component, active.entry == binding.entry,
              let config = components.settings[binding.id], let definition = installed?[binding.component]?.definition(binding) else { throw invalid }
        let docs = execution["action"]?.text == "documents"
        let writing = ["commit","delete"].contains(execution["action"]?.text ?? "")
        let descriptors = docs ? definition["resources"]?.list.filter { $0["type"]?.text == "documents" } ?? [] : definition["datasets"]?.list ?? []
        guard let key = execution["slot"]?.stringValue ?? (descriptors.count == 1 ? descriptors.first?["id"]?.stringValue : nil) else { throw invalid }
        if let slots = config["slots"] {
            guard let grant = slots[key] else { throw invalid }
            let set = try checkSlot(grant,key:key,binding:binding,definition:definition)
            guard set.permitsFavoriteAccess(binding, execution: execution),
                  docs == (set.definition == ComponentDataset.documents),
                  !writing || grant["permissions"]?.strings.contains("manage") == true else { throw invalid }
            if let fields = grant["fields"] {
                guard let names = fields[try execution.field("collection")]?.strings else { throw invalid }
                return (set,Set(names).union(["version"]))
            }
            return (set,nil)
        }
        guard !docs, let id = config["dataset"]?.uuid, let set = components.datasets[id], set.area == binding.area,
              set.permitsFavoriteAccess(binding, execution: execution),
              descriptors.contains(where:{ $0["id"]?.text == key && $0 == set.definition }),
              !writing || set.manager?.uuidString == binding.component else { throw invalid }
        return (set,nil)
    }

    func grantedDataset(_ binding:ComponentBinding, execution:CJ) throws -> ComponentDataset {
        try storageAccess(binding,execution:execution).dataset
    }

    func grantedRecord(_ binding:ComponentBinding, slot:String?, collection:String, id:String, version:Int) throws -> CJ {
        var execution = ["action":CJ.string("get"),"collection":.string(collection)]
        execution["slot"] = slot.map(CJ.string)
        let access = try storageAccess(binding,execution:.object(execution))
        guard let row = try access.dataset.query(.object(execution),input:.object(["id":.string(id)]),projection:access.projection)["item"],
              row["version"]?.intValue == version else { throw ComponentAdapterError.conflict }
        return row
    }

    func grantedDocuments(_ binding:ComponentBinding, slot:String?, permission:String) throws -> [LibraryDocument] {
        let invalid = ComponentAdapterError.denied
        let active = try activeBinding(binding.id)
        guard active.kind == .connector, active.version == binding.version, active.generation == binding.generation,
              let definition = installed?[active.component]?.definition(active) else { throw invalid }
        let choices = definition["resources"]?.list.filter { $0["type"]?.text == "documents" } ?? []
        guard let key = slot ?? (choices.count == 1 ? choices.first?["id"]?.stringValue : nil) else { throw invalid }
        if let grants = components.settings[active.id]?["slots"] {
            guard let grant = grants[key], grant["permissions"]?.strings.contains(permission) == true else { throw invalid }
            let set = try checkSlot(grant,key:key,binding:active,definition:definition)
            guard set.definition == ComponentDataset.documents else { throw invalid }
            let ids = Set(set.documentIDs)
            return (documents ?? []).filter { $0.binding == set.id && ids.contains($0.id) }
        }
        guard choices.contains(where: { $0["id"]?.text == key }), components.datasets[binding.id] == nil,
              ["list","search","read","manage"].contains(permission) else { throw invalid }
        return (documents ?? []).filter { $0.binding == binding.id }
    }
}

extension ServerState {
    func contextDocuments(_ binding:ComponentBinding, local:Bool) -> [LibraryDocument] {
        guard components.datasets[binding.id]?.copiesVerified != false else { return [] }
        if let slots = components.settings[binding.id]?["slots"]?.objectValue {
            return slots.keys.sorted().flatMap { slot -> [LibraryDocument] in
                let allowed = Set(slots[slot]?["permissions"]?.strings ?? [])
                guard allowed.isSuperset(of:["reference","read","search"]), local || allowed.contains("outbound") else { return [] }
                return (try? grantedDocuments(binding,slot:slot,permission:"reference")) ?? []
            }
        }
        // Frozen prototype sources retain their prior scope. Mere possession
        // of an old binding UUID never grants a new installation access.
        guard installed?[binding.component]?.definitions == nil || components.datasets[binding.id] == nil else { return [] }
        return (documents ?? []).filter { $0.binding == binding.id }
    }

    func documentReader(_ doc:LibraryDocument, requested:UUID?, permission:String) -> ComponentBinding? {
        for binding in bindings ?? [] where binding.kind == .connector && (requested == nil || requested == binding.id) {
            if let slots = components.settings[binding.id]?["slots"]?.objectValue {
                for (key,grant) in slots where grant["dataset"]?.uuid == doc.binding {
                    if (try? grantedDocuments(binding,slot:key,permission:permission))?.contains(where:{ $0.id == doc.id }) == true { return binding }
                }
            } else if doc.binding == binding.id, components.datasets[binding.id] == nil { return try? activeBinding(binding.id) }
        }
        return nil
    }

    /// Clean legacy active collections are indexed in-place. No names are
    /// matched, files copied, IDs regenerated or previously missing grants added.
    mutating func migrateDocumentCollections(registry:ComponentRegistry) throws {
        let grouped = Dictionary(grouping:documents ?? [],by:\.binding)
        let identities = Dictionary(grouping:documents ?? [],by:\.id)
        func valid(_ docs:[LibraryDocument]) -> Bool {
            guard Set(docs.map(\.name)).count == docs.count else { return false }
            return docs.allSatisfy { doc in
                guard identities[doc.id]?.count == 1, doc.version >= 0,
                      let bytes = try? LocalImport.read(registry.file(doc.id),limit:2097152) else { return false }
                return LocalImport.digest(bytes) == doc.digest
            }
        }
        // Existing detached and prototype sets never gain an active grant.
        // Quarantine bad membership or bytes. Retry verification on next launch.
        for (key,set) in components.datasets where set.definition == ComponentDataset.documents {
            try Task.checkCancellation()
            let docs = grouped[key] ?? []
            let complete = docs.count == set.documentIDs.count && Set(docs.map(\.id)) == Set(set.documentIDs)
                && docs.allSatisfy { identities[$0.id]?.count == 1 }
            components.datasets[key]?.copiesVerified = complete && (set.copiesVerified == true || valid(docs))
        }
        for (key,docs) in grouped {
            try Task.checkCancellation()
            let matches = (bindings ?? []).filter { $0.id == key && $0.kind == .connector }
            guard components.datasets[key] == nil, matches.count == 1, let binding = matches.first,
                  let definition = installed?[binding.component]?.definition(binding),
                  components.settings[key]?["slots"] == nil else { continue }
            let resources = definition["resources"]?.list.filter { $0["type"]?.text == "documents" } ?? []
            let verified = valid(docs)
            var set = ComponentDataset(id:key,area:binding.area,name:components.settings[key]?["name"]?.text ?? binding.entry,
                                       definition:ComponentDataset.documents,documentIDs:docs.map(\.id),source:UUID(uuidString:binding.component))
            set.copiesVerified = verified
            if verified, resources.count == 1, let slot = resources.first?["id"]?.stringValue {
                set.manager = set.source
                var fields = components.settings[key]?.objectValue ?? [:]
                let permissions = ["manage","list","search","read","reference"] + (binding.eligible ? ["outbound"] : [])
                var grants: [String:CJ] = [slot:.object(["dataset":.id(key),"permissions":.array(permissions.map(CJ.string))])]
                if let other = fields["dataset"]?.uuid, let data = components.datasets[other],
                   let id = data.definition["id"]?.stringValue, id != slot, data.manager == set.source {
                    grants[id] = .object(["dataset":.id(other),"permissions":.array([.string("read"),.string("manage")])])
                }
                fields["slots"] = .object(grants)
                components.settings[key] = .object(fields)
            }
            components.datasets[key] = set
        }
    }
}
