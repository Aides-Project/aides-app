import Foundation
import AidesCore

/// One adjacent schema version, with no scripts or external effects. The
/// second pass inside StateStore must reproduce the user's exact preview.
struct DatasetMigration {
    enum Phase { case copied, converted, validated }
    let candidate: ComponentDataset
    let ticket: CJ

    init(source: ComponentDataset, target: CJ, package: InstalledComponent,
         checkpoint: (Phase) throws -> Void = { _ in }) throws {
        let conflict = ComponentAdapterError.conflict
        guard let owner = package.installation, package.generation != nil,
              source.definition != ComponentDataset.documents, source.documentIDs.isEmpty,
              let id = source.definition["id"]?.stringValue, target["id"]?.text == id,
              let from = source.definition["version"]?.intValue, from > 0, from < Int.max,
              target["version"]?.intValue == from + 1, source.revision >= 0, source.revision < Int.max,
              let steps = target["migration"]?["changes"]?.arrayValue, (1...16).contains(steps.count),
              let migration = target["migration"], migration["from"]?.intValue == from
        else { throw conflict }
        try migration.fields("from changes","migration")
        try PackageSchema.datasets(.object(["datasets":.array([source.definition])]),path:"migration/source")
        try PackageSchema.datasets(.object(["datasets":.array([target])]),path:"migration/target",
            minimum:package.manifest.minAidesVersion ?? "0.0.0")
        // Do not allow a change to civil-time rules to bypass protected fields.
        if steps.contains(where:{ $0["optional"] != nil }), source.definition["civilTimes"] != target["civilTimes"] {
            throw conflict
        }
        try source.validate()
        let before = try source.definition.entries("collections","dataset")
        let after = try target.entries("collections","dataset")
        guard before.map({ $0["id"] }) == after.map({ $0["id"] }) else { throw conflict }

        var copy = source
        copy.definition = target
        copy.manager = owner
        copy.revision += 1
        try checkpoint(.copied)

        var changed = Set<String>()
        var summary = [String]()
        var addedBytes = 0
        for step in steps {
            try Task.checkCancellation()
            try step.fields("collection rename add optional","migration/change")
            let name = try step.field("collection")
            guard changed.insert(name).inserted,
                  let index = before.firstIndex(where: { $0["id"] == .string(name) }),
                  let oldSchema = before[index]["schema"], let newSchema = after[index]["schema"],
                  let old = oldSchema["properties"]?.objectValue, let new = newSchema["properties"]?.objectValue,
                  old["id"] != nil, old["version"] == nil, new["version"] == nil else { throw conflict }
            let rename = step["rename"] ?? .object([:])
            let add = step["add"] ?? .array([])
            let optional = step["optional"]?.strings ?? []
            guard let renamed = rename.objectValue, let additions = add.arrayValue else { throw conflict }
            var defaults = [String:CJ]()
            var mapped = old
            for field in renamed.keys.sorted() {
                let key = try rename.field(field)
                guard field != "id", old[key] == nil, mapped[key] == nil,
                      let descriptor = mapped.removeValue(forKey:field) else { throw conflict }
                mapped[key] = descriptor
                summary.append("\(name).\(field) → \(key)")
            }
            for field in additions {
                guard let key = field.stringValue, mapped[key] == nil,
                      let descriptor = new[key], let value = descriptor["default"],
                      ["string","boolean","integer","number"].contains(descriptor["type"]?.text ?? ""),
                      descriptor["format"] == nil || ["decimal","date","date-time"].contains(descriptor["format"]?.text ?? "")
                else { throw conflict }
                let bytes = try JSONEncoder().encode(value)
                guard bytes.count <= 128 else { throw conflict }
                addedBytes += (bytes.count + key.utf8.count + 4) * (source.records[name]?.count ?? 0)
                guard addedBytes <= 8 * 1024 * 1024 else { throw conflict }
                defaults[key] = value
                mapped[key] = descriptor
                summary.append("+ \(name).\(key) = " + String(decoding:bytes,as:UTF8.self))
            }
            for field in optional { summary.append("\(name).\(field): required → optional") }
            guard mapped == new, summary.count <= 16 else { throw conflict }
            // Only the explicitly reviewed fields may leave the required set.
            // Preserve every descriptor, reference and uniqueness constraint.
            func key(_ s:String) -> String { renamed[s]?.text ?? s }
            var expected = before[index].objectValue ?? [:]
            var schema = oldSchema.objectValue ?? [:]
            schema["properties"] = .object(mapped)
            let previous = Set((oldSchema["required"]?.strings ?? []).map(key))
            let required = Set(newSchema["required"]?.strings ?? [])
            guard previous.subtracting(required) == Set(optional),
                  required.subtracting(previous).isSubset(of:defaults.keys) else { throw conflict }
            schema["required"] = newSchema["required"]
            expected["schema"] = .object(schema)
            if let unique = expected["unique"] {
                expected["unique"] = .array(unique.strings.map { .string(key($0)) })
            }
            if let refs = expected["references"] {
                var updated = [String:CJ]()
                guard let pairs = refs.objectValue else { throw conflict }
                for (field,value) in pairs {
                    guard old[field] != nil, updated[key(field)] == nil else { throw conflict }
                    updated[key(field)] = value
                }
                expected["references"] = .object(updated)
            }
            guard .object(expected) == after[index] else { throw conflict }
            if !renamed.isEmpty || !defaults.isEmpty, let rows = source.records[name] {
                copy.records[name] = try rows.map { row in
                    try Task.checkCancellation()
                    guard var fields = row.objectValue else { throw conflict }
                    for (field,destination) in renamed {
                        guard fields[destination.text] == nil else { throw conflict }
                        fields[destination.text] = fields.removeValue(forKey:field)
                    }
                    for (field,value) in defaults {
                        guard fields[field] == nil else { throw conflict }
                        fields[field] = value
                    }
                    return .object(fields)
                }
            }
        }
        for (old,new) in zip(before,after) where !changed.contains(old["id"]?.text ?? "") {
            guard old == new else { throw conflict }
        }
        try checkpoint(.converted)
        try copy.validate()
        try checkpoint(.validated)
        candidate = copy
        ticket = .object(["dataset":.id(source.id),"area":.id(source.area),"installation":.id(owner),
            "from":.int(from),"to":.int(from+1),"revision":.int(source.revision),
            "sourceDigest":.string(try TaskBasis.fingerprint(source)),
            "packageDigest":.string(try TaskBasis.fingerprint(package)),
            "resultDigest":.string(try TaskBasis.fingerprint(copy)),
            "changes":.array(summary.map(CJ.string))])
    }
}

extension ServerState {
    func preparedMigration(_ payload:CJ, source:ComponentDataset, package:InstalledComponent) throws -> DatasetMigration {
        guard source.area == payload["area"]?.uuid, source.id == payload["dataset"]?.uuid,
              let version = source.definition["version"]?.intValue, version < Int.max else { throw ComponentAdapterError.conflict }
        try requireArea(source.area)
        let candidates = (package.manifest.connectors ?? []).flatMap { entry in
            package.definitions?[entry.entry]?["datasets"]?.list ?? []
        }.filter { $0["id"] == source.definition["id"] && $0["version"]?.intValue == version+1 }
        guard candidates.count == 1, let target = candidates.first else { throw ComponentAdapterError.conflict }
        return try DatasetMigration(source:source,target:target,package:package)
    }
}
