import Foundation
import AidesCore

/// The public v1 profile permits only inline, bounded schemas. Check the entire
/// declaration before validating a default or accepting any runtime input.
enum PackageSchema {
    private static let types = Set(["object","array","integer","number","string","boolean","null"])
    private static let formats = Set(["date","date-time","decimal","uuid","resource","account","dataset","credential","reference","attachment"])

    static func validate(_ spec: CJ?, path: String, depth: Int = 0) throws {
        func error(_ field: String) -> StorageError { StorageError("schema: \(path)/\(field)") }
        guard let spec, depth <= 8, let type = spec["type"]?.stringValue, types.contains(type) else { throw error("type") }
        try spec.fields("type title description default enum properties required items minimum maximum minLength maxLength minItems maxItems additionalProperties scale format", path)
        for key in ["title","description"] where spec[key] != nil && spec[key]?.stringValue == nil { throw error(key) }
        if let format = spec["format"] {
            guard type == "string", formats.contains(format.text) else { throw error("format") }
        }
        if let scale = spec["scale"] {
            guard spec["format"] == .string("decimal"), let n = scale.intValue, (0...8).contains(n) else { throw error("scale") }
        }
        if let properties = spec["properties"] {
            guard type == "object", let fields = properties.objectValue, fields.count <= 128 else { throw error("properties") }
            for (name, child) in fields {
                guard name.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]{0,63}/) != nil else { throw error("properties/"+name) }
                try validate(child,path:path+"/properties/"+name,depth:depth+1)
            }
        }
        if let required = spec["required"] {
            guard let keys = required.arrayValue,
                  keys.allSatisfy({ spec["properties"]?[$0.text] != nil }) else { throw error("required") }
        }
        if let extra = spec["additionalProperties"], extra.boolValue == nil { throw error("additionalProperties") }
        if type == "array" { try validate(spec["items"],path:path+"/items",depth:depth+1) }
        for (min,max) in [("minimum","maximum"),("minLength","maxLength"),("minItems","maxItems")] {
            for key in [min,max] {
                guard let raw = spec[key] else { continue }
                guard case .number(let value) = raw,
                      min == "minimum" || (raw.intValue != nil && value >= 0 && value <= 9_007_199_254_740_991)
                else { throw error(key) }
            }
            if case .number(let lo) = spec[min], case .number(let hi) = spec[max], lo > hi { throw error(max) }
        }
        if let choices = spec["enum"] {
            guard let values = choices.arrayValue, (1...128).contains(values.count) else { throw error("enum") }
            for (i, choice) in values.enumerated() {
                guard choice.stringValue != nil || choice.boolValue != nil || type == "integer" || type == "number",
                      !values.prefix(i).contains(choice),
                      (try? ComponentSchema.check(choice,spec)) != nil else { throw error("enum") }
            }
        }
        if let value = spec["default"] {
            do {
                try ComponentSchema.check(value,spec)
                try minimumItems(value,spec)
            } catch { throw StorageError("schema: \(path)/default") }
        }
    }

    private static func minimumItems(_ value:CJ,_ schema:CJ) throws {
        if let array = value.arrayValue, let item = schema["items"] {
            guard array.count >= (schema["minItems"]?.intValue ?? 0) else { throw StorageError("minItems") }
            for child in array { try minimumItems(child,item) }
        }
        for (field,child) in value.objectValue ?? [:] {
            if let spec = schema["properties"]?[field] { try minimumItems(child,spec) }
        }
    }

    static func datasets(_ body:CJ,path:String,minimum:String? = nil) throws {
        for (i,set) in try body.entries("datasets",path).enumerated() {
            let at = path + "/datasets/\(i)"
            guard let version = set["version"]?.intValue, (1...9_007_199_254_740_991).contains(version),
                  set["collections"]?.arrayValue != nil else { throw StorageError("dataset: " + at) }
            let civilTimes = try CivilTimeFields.rules(for:set)
            let collections = try set.entries("collections",at)
            for (j,item) in collections.enumerated() {
                try validate(item["schema"],path:at+"/collections/\(j)/schema")
            }
            if let migration = set["migration"] {
                try validateMigration(migration, version:version, collections:collections,
                    civilTimes:civilTimes, minimum:minimum, path:at+"/migration")
            }
        }
    }

    /// An update cannot silently make previously required fields optional by
    /// omitting the migration and reusing the installed dataset version.
    static func checkReplacement(from prior:CJ, to updated:CJ) throws {
        for set in updated["datasets"]?.list ?? [] {
            guard let old = prior["datasets"]?.list.first(where:{
                $0["id"] == set["id"] && $0["version"] == set["version"]
            }) else { continue }
            for item in set["collections"]?.list ?? [] {
                guard let previous = old["collections"]?.list.first(where:{ $0["id"] == item["id"] }) else { continue }
                let required = Set(previous["schema"]?["required"]?.strings ?? [])
                guard required.isSubset(of:item["schema"]?["required"]?.strings ?? []) else {
                    throw StorageError("Use a new dataset version to relax required fields.")
                }
            }
        }
    }

    // A fresh installation has no previous dataset. Validate the plan against
    // the target now, then compare both schemas again at preview and commit.
    private static func validateMigration(_ migration:CJ, version:Int, collections:[CJ],
                                          civilTimes:[CivilTimeFields], minimum:String?, path:String) throws {
        try migration.fields("from changes",path)
        guard version > 1, migration["from"]?.intValue == version-1,
              let changes = migration["changes"]?.arrayValue, (1...16).contains(changes.count)
        else { throw StorageError("migration: " + path) }
        var seen = Set<String>()
        var total = 0
        for (i,step) in changes.enumerated() {
            let at = path + "/changes/\(i)"
            let invalid = StorageError("migration: " + at)
            try step.fields("collection rename add optional",at)
            let name = try step.field("collection")
            guard seen.insert(name).inserted,
                  let item = collections.first(where:{ $0["id"] == .string(name) }),
                  let schema = item["schema"], let properties = schema["properties"]?.objectValue,
                  properties["id"] != nil, properties["version"] == nil,
                  let rename = (step["rename"] ?? .object([:])).objectValue else { throw invalid }
            let add = step["add"] == nil ? [] : try step.packageArray("add",at)
            let optional = step["optional"] == nil ? [] : try step.packageArray("optional",at)
            let count = rename.count + add.count + optional.count
            total += count
            guard count > 0, total <= 16 else { throw invalid }
            var touched:Set<String> = ["id","version"]
            for (from,to) in rename {
                guard from.wholeMatch(of:/[A-Za-z][A-Za-z0-9_-]{0,63}/) != nil,
                      properties[from] == nil, properties[to.text] != nil,
                      touched.insert(from).inserted, touched.insert(to.text).inserted else { throw invalid }
            }
            for key in add {
                guard touched.insert(key).inserted, let field = properties[key], field["default"] != nil,
                      ["string","integer","number","boolean"].contains(field["type"]?.text ?? ""),
                      field["format"] == nil || ["date","date-time","decimal"].contains(field["format"]?.text ?? "")
                else { throw invalid }
            }
            guard step["optional"] != nil else { continue }
            if let minimum, try PackageContract.precedes(minimum,"0.8.1") {
                throw StorageError("version: " + at + "/optional")
            }
            let unique = item["unique"] ?? .array([])
            guard !optional.isEmpty, unique.arrayValue?.count == unique.strings.count,
                  item["references"] == nil || item["references"]?.objectValue != nil else { throw invalid }
            touched.formUnion(schema["required"]?.strings ?? [])
            touched.formUnion(unique.strings)
            for fields in civilTimes where fields.collection == name {
                touched.formUnion([fields.date,fields.time,fields.zone])
            }
            for key in optional {
                guard touched.insert(key).inserted, item["references"]?[key] == nil,
                      let field = properties[key],
                      ["string","integer","number","boolean"].contains(field["type"]?.text ?? ""),
                      field["format"] == nil || ["date","date-time","decimal","uuid"].contains(field["format"]?.text ?? "")
                else { throw invalid }
            }
        }
    }
}
