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

    static func datasets(_ body:CJ,path:String) throws {
        for (i,set) in try body.entries("datasets",path).enumerated() {
            let at = path + "/datasets/\(i)"
            guard let version = set["version"]?.intValue, (1...9_007_199_254_740_991).contains(version),
                  set["collections"]?.arrayValue != nil else { throw StorageError("dataset: " + at) }
            _ = try CivilTimeFields.rules(for:set)
            for (j,item) in try set.entries("collections",at).enumerated() {
                try validate(item["schema"],path:at+"/collections/\(j)/schema")
            }
        }
    }
}
