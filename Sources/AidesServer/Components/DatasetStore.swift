import AidesCore
import Foundation

enum ComponentSchema {
    static func check(_ value:CJ, _ schema:CJ, strict:Bool = true) throws {
        let error = StorageError("Input does not match the declared schema.")
        if let choices = schema["enum"]?.arrayValue, !choices.contains(value) { throw error }
        switch schema["type"]?.text {
        case "object":
            guard let object = value.objectValue, object.count <= 128,
                  Set(schema["required"]?.strings ?? []).isSubset(of:object.keys) else { throw error }
            for (name,child) in object {
                if let field = schema["properties"]?[name] { try check(child,field,strict:strict) }
                else if schema["additionalProperties"]?.boolValue == false || (strict && schema["properties"] != nil) { throw error }
            }
        case "array":
            guard let items = value.arrayValue, items.count >= (schema["minItems"]?.intValue ?? 0), items.count <= (schema["maxItems"]?.intValue ?? 10000) else { throw error }
            if let item = schema["items"] { for v in items { try check(v,item,strict:strict) } }
        case "string":
            guard let text = value.stringValue, text.count >= (schema["minLength"]?.intValue ?? 0),
                  text.count <= (schema["maxLength"]?.intValue ?? 524288) else { throw error }
            switch schema["format"]?.text {
            case "decimal":
                guard text.wholeMatch(of:/-?(0|[1-9][0-9]{0,23})(\.[0-9]{1,8})?/) != nil,
                      (text.split(separator:".").dropFirst().first?.count ?? 0) <= (schema["scale"]?.intValue ?? 8) else { throw error }
            case "date":
                let f = DateFormatter()
                f.locale = Locale(identifier:"en_US_POSIX")
                f.dateFormat = "yyyy-MM-dd"
                guard let date = f.date(from:text), f.string(from:date) == text else { throw error }
            case "date-time": guard ISO8601DateFormatter().date(from:text) != nil else { throw error }
            case "uuid": guard value.uuid != nil else { throw error }
            default: break
            }
        case "integer","number":
            guard case let .number(x) = value, schema["type"] == .string("number") || value.intValue != nil else { throw error }
            if case let .number(minimum)? = schema["minimum"], x < minimum { throw error }
            if case let .number(maximum)? = schema["maximum"], x > maximum { throw error }
        case "boolean": guard value.boolValue != nil else { throw error }
        case "null": guard value == .null else { throw error }
        default: throw error
        }
    }
}

extension ComponentDataset {
    func validate() throws {
        let collections = try definition.entries("collections","dataset")
        guard records.keys.allSatisfy({ key in collections.contains(where: { $0["id"]?.text == key }) }) else { throw ComponentAdapterError.invalid }
        for collection in collections {
            let key = try collection.field("id")
            guard let schema = collection["schema"] else { throw ComponentAdapterError.invalid }
            var ids = Set<String>()
            var unique = Set<String>()
            for record in records[key] ?? [] {
                guard ids.insert(try record.field("id")).inserted, var values = record.objectValue else { throw ComponentAdapterError.conflict }
                values.removeValue(forKey:"version")
                try ComponentSchema.check(.object(values),schema)
                for field in collection["unique"]?.strings ?? [] {
                    guard let value = values[field], unique.insert(field+":"+(try TaskBasis.fingerprint(value))).inserted else { throw ComponentAdapterError.conflict }
                }
                for (field,target) in collection["references"]?.objectValue ?? [:] {
                    guard let ref = values[field], records[target.text]?.contains(where: { $0["id"] == ref }) == true else { throw ComponentAdapterError.conflict }
                }
            }
        }
    }

    mutating func perform(_ execution:CJ, input:CJ, effects:Set<String>, installation:UUID) throws -> CJ {
        let key = try execution.field("collection")
        guard definition["collections"]?.list.contains(where: { $0["id"] == .string(key) }) == true else { throw ComponentAdapterError.denied }
        var rows = records[key] ?? []
        switch try execution.field("action") {
        case "list","summary","get":
            if let filter = input["filter"]?.objectValue {
                rows = rows.filter { row in filter.allSatisfy { row[$0.key] == $0.value } }
            }
            if execution["action"] == .string("get") {
                guard let item = rows.first(where: { $0["id"] == input["id"] }) else { throw ComponentAdapterError.invalid }
                return .object(["item":item,"revision":.int(revision)])
            }
            if execution["action"] == .string("summary") {
                let field = try execution.field("field")
                var sum = Decimal.zero
                for row in rows {
                    var number: Decimal
                    if let text = row[field]?.stringValue, let n = Decimal(string:text,locale:Locale(identifier:"en_US_POSIX")) { number = n }
                    else if let n = row[field]?.intValue { number = Decimal(n) }
                    else { throw ComponentAdapterError.invalid }
                    var next = Decimal.zero
                    guard NSDecimalAdd(&next,&sum,&number,.plain) == .noError else { throw ComponentAdapterError.limit }
                    sum = next
                }
                return .object(["total":.int(rows.count),"sum":.string(NSDecimalNumber(decimal:sum).stringValue),"revision":.int(revision)])
            }
            if let sort = input["sort"]?.stringValue { rows.sort { ($0[sort]?.text ?? "") < ($1[sort]?.text ?? "") } }
            let items = rows.dropFirst(max(0,input["offset"]?.intValue ?? 0)).prefix(min(500,max(1,input["limit"]?.intValue ?? 100)))
            return .object(["items":.array(Array(items)),"total":.int(rows.count),"revision":.int(revision)])
        case "commit","delete":
            guard manager == installation, input["revision"]?.intValue == revision, revision < Int.max else { throw ComponentAdapterError.conflict }
            var changed = 0
            if execution["action"] == .string("delete") {
                guard effects.contains("delete"), let index = rows.firstIndex(where:{ $0["id"] == input["id"] }),
                      rows[index]["version"] == input["version"] else { throw ComponentAdapterError.conflict }
                rows.remove(at:index)
                changed += 1
            } else {
                guard let batch = input["records"]?.arrayValue, (1...1000).contains(batch.count) else { throw ComponentAdapterError.invalid }
                for record in batch {
                    let id = try record.field("id")
                    guard var values = record.objectValue else { throw ComponentAdapterError.invalid }
                    if let i = rows.firstIndex(where:{ $0["id"] == .string(id) }) {
                        var old = rows[i].objectValue ?? [:]
                        let version = old.removeValue(forKey:"version")?.intValue ?? 0
                        let expected = values.removeValue(forKey:"version")?.intValue
                        if values == old { continue }
                        guard effects.contains("update"), expected == version, version < Int.max else { throw ComponentAdapterError.conflict }
                        values["version"] = .int(version+1)
                        rows[i] = .object(values)
                    } else {
                        guard effects.contains("create"), values["version"] == nil else { throw ComponentAdapterError.denied }
                        values["version"] = .int(1)
                        rows.append(.object(values))
                    }
                    changed += 1
                }
            }
            if changed > 0 {
                var copy = self
                copy.records[key] = rows
                try copy.validate()
                copy.revision += 1
                self = copy
            }
            return .object(["revision":.int(revision),"changed":.int(changed)])
        default: throw ComponentAdapterError.invalid
        }
    }

    func exportCSV() throws -> String {
        func quote(_ text:String) -> String {
            let clean = ("=+-@\t\r".contains(text.first ?? " ") ? "'" : "") + text
            return "\"" + clean.replacingOccurrences(of:"\"",with:"\"\"") + "\""
        }
        var lines = ["collection,id,field,value"]
        for key in records.keys.sorted() {
            for row in records[key] ?? [] {
                for field in (row.objectValue ?? [:]).keys.sorted() {
                    guard let value = row[field] else { continue }
                    let encoded = try JSONEncoder().encode(value)
                    lines.append([key,try row.field("id"),field,value.stringValue ?? String(decoding:encoded,as:UTF8.self)].map(quote).joined(separator:","))
                }
            }
        }
        return lines.joined(separator:"\r\n")
    }
}
