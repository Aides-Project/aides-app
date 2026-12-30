import Foundation
import AidesCore

/// Declarative operations only. A reader's projection is the entire field universe,
/// including predicates and aggregation (a hidden value cannot influence row order).
private enum DatasetValue: Comparable, Hashable {
    case number(Decimal), text(String), instant(Date), missing

    init(_ raw:CJ?, schema:CJ) throws {
        guard let raw, raw != .null else { self = .missing; return }
        switch raw {
        case .number(let value):
            guard value.isFinite, let n = Decimal(string:String(value),locale:Locale(identifier:"en_US_POSIX")) else { throw ComponentAdapterError.invalid }
            self = .number(n)
        case .string(let value):
            switch schema["format"]?.text {
            case "decimal":
                guard let n = Decimal(string:value,locale:Locale(identifier:"en_US_POSIX")) else { throw ComponentAdapterError.invalid }
                self = .number(n)
            case "date-time":
                guard let date = try? Date(value,strategy:.iso8601) else { throw ComponentAdapterError.invalid }
                self = .instant(date)
            default: self = .text(value)
            }
        case .bool(let b): self = .number(b ? 1 : 0)
        default: throw ComponentAdapterError.invalid
        }
    }
    static func <(a:Self,b:Self) -> Bool {
        switch (a,b) {
        case (.number(let x),.number(let y)): x < y
        case (.instant(let x),.instant(let y)): x < y
        case (.text(let x),.text(let y)): x < y
        case (.missing,_): false
        case (_,.missing): true
        default: false
        }
    }
}

private struct DatasetStatistics {
    var total = 0, count = 0
    var sum = Decimal.zero
    var min: (DatasetValue,CJ)?, max: (DatasetValue,CJ)?
    mutating func append(_ raw:CJ?, schema:CJ) throws {
        total += 1
        guard let raw, raw != .null else { return }
        let key = try DatasetValue(raw,schema:schema)
        count += 1
        if min.map({ key < $0.0 }) ?? true { min = (key,raw) }
        if max.map({ key > $0.0 }) ?? true { max = (key,raw) }
        if case .number(var n) = key {
            var result = Decimal.zero
            guard NSDecimalAdd(&result,&sum,&n,.plain) == .noError else { throw ComponentAdapterError.limit }
            sum = result
        }
    }
    func result(numeric:Bool) throws -> [String:CJ] {
        var average = CJ.null
        if numeric && count > 0 {
            var amount = sum, divisor = Decimal(count), quotient = Decimal.zero
            let status = NSDecimalDivide(&quotient,&amount,&divisor,.bankers)
            guard status == .noError || status == .lossOfPrecision else { throw ComponentAdapterError.limit }
            var rounded = Decimal.zero
            NSDecimalRound(&rounded,&quotient,8,.bankers)
            average = .string(NSDecimalNumber(decimal:rounded).stringValue)
        }
        return ["total":.int(total),"count":.int(count),"min":min?.1 ?? .null,"max":max?.1 ?? .null,
                "sum":numeric ? .string(NSDecimalNumber(decimal:sum).stringValue) : .null, "average":average]
    }
}

extension ComponentDataset {
    func query(_ execution:CJ, input:CJ, projection:Set<String>? = nil, cloudAgent:Bool = false) throws -> CJ {
        let collection = try execution.field("collection")
        guard let shape = definition["collections"]?.list.first(where:{ $0["id"] == .string(collection) }),
              let schema = shape["schema"] else { throw ComponentAdapterError.denied }
        var fields = schema["properties"]?.objectValue ?? [:]
        // Legacy untyped collections retain id-only access. Custom keys require a schema.
        if fields["id"] == nil { fields["id"] = .object(["type":.string("string")]) }
        fields["version"] = .object(["type":.string("integer")])
        let exposed = projection ?? Set(fields.keys)
        func field(_ key:String) throws -> CJ {
            guard let schema = fields[key], exposed.contains(key) else { throw ComponentAdapterError.denied }
            return schema
        }
        let invalid = ComponentAdapterError.invalid
        func strings(_ name:String, max:Int) throws -> Set<String>? {
            guard let value = input[name] else { return nil }
            guard let list = value.arrayValue, list.count <= max, value.strings.count == list.count else { throw invalid }
            return Set(value.strings)
        }
        let ids = try strings("ids",max:500)
        let requested = try strings("fields",max:128) ?? exposed
        guard !requested.isEmpty, requested.isSubset(of:exposed), requested.isSubset(of:fields.keys) else { throw ComponentAdapterError.denied }
        let legacy = schema["properties"] == nil && projection == nil && input["fields"] == nil
        func project(_ row:CJ) -> CJ {
            if legacy { return row }
            return .object((row.objectValue ?? [:]).filter { requested.contains($0.key) })
        }
        if let stamp = input["revision"], stamp.intValue != revision { throw ComponentAdapterError.conflict }
        var tests = [(CJ) throws -> Bool]()
        var exact = [String:CJ]()
        func add(_ key:String,_ op:String,_ raw:CJ) throws {
            let schema = try field(key)
            guard tests.count + exact.count < 16, ["eq","ne","lt","lte","gt","gte","contains"].contains(op),
                  raw != .null || ["eq","ne"].contains(op) else { throw invalid }
            if op == "contains" {
                guard schema["type"] == .string("string"), schema["format"] == nil,
                      let term = raw.stringValue, (1...256).contains(term.count) else { throw invalid }
                tests.append { row in row[key]?.stringValue?.localizedCaseInsensitiveContains(term) == true }
                return
            }
            if raw != .null { try ComponentSchema.check(raw,schema) }
            let expected = try DatasetValue(raw,schema:schema)
            tests.append { row in
                let actual = try DatasetValue(row[key],schema:schema)
                switch op {
                case "eq": return actual == expected
                case "ne": return actual != expected
                case "lt": return actual != .missing && actual < expected
                case "lte": return actual != .missing && actual <= expected
                case "gt": return actual != .missing && actual > expected
                default: return actual != .missing && actual >= expected
                }
            }
        }
        if let filter = input["filter"] {
            guard let object = filter.objectValue else { throw invalid }
            guard object.count <= 16 else { throw invalid }
            for (key,value) in object {
                let spec = try field(key)
                if value != .null, spec["format"] == nil, ["string","integer","boolean"].contains(spec["type"]?.text ?? "") {
                    try ComponentSchema.check(value,spec)
                    exact[key] = value
                } else { try add(key,"eq",value) }
            }
        }
        if let filter = input["where"] {
            guard let array = filter.arrayValue else { throw invalid }
            for condition in array {
                guard let value = condition["value"], condition.objectValue?.count == 3 else { throw invalid }
                try add(condition.field("field"),condition.field("op"),value)
            }
        }
        guard ids == nil || exposed.contains("id") else { throw ComponentAdapterError.denied }
        var rows = records[collection] ?? []
        if exact.count == 1, let (key,value) = exact.first { rows = rows.filter { $0[key] == value } }
        else if !exact.isEmpty { rows = rows.filter { row in exact.allSatisfy { row[$0.key] == $0.value } } }
        if !tests.isEmpty || ids != nil {
            rows = try rows.filter { row in
                if let ids, !ids.contains(row["id"]?.text ?? "") { return false }
                return try tests.allSatisfy { try $0(row) }
            }
        }
        switch execution["action"]?.text {
        case "get":
            guard exposed.contains("id"), let id = input["id"]?.stringValue,
                  let row = rows.first(where:{ $0["id"] == .string(id) }) else { throw invalid }
            return .object(["item":project(row),"revision":.int(revision)])
        case "summary":
            let name = try execution.field("field"), schema = try field(name)
            let numeric = schema["format"]?.text == "decimal" || ["integer","number"].contains(schema["type"]?.text ?? "")
            let group = input["groupBy"]?.stringValue
            if input["groupBy"] != nil && group == nil { throw invalid }
            let groupSchema = try group.map(field)
            var stats = DatasetStatistics(), groups = [DatasetValue:DatasetStatistics](), labels = [DatasetValue:CJ]()
            for row in rows {
                try stats.append(row[name],schema:schema)
                if let group, let groupSchema {
                    let key = try DatasetValue(row[group],schema:groupSchema)
                    if labels[key] == nil { labels[key] = row[group] ?? .null }
                    guard labels.count <= 500 else { throw ComponentAdapterError.limit }
                    try groups[key,default:.init()].append(row[name],schema:schema)
                }
            }
            var result = try stats.result(numeric:numeric)
            result["revision"] = .int(revision)
            if group != nil {
                result["groups"] = .array(try groups.keys.sorted().map { key in
                    var dict = try groups[key]?.result(numeric:numeric) ?? [:]
                    dict["key"] = labels[key]
                    return .object(dict)
                })
            }
            return .object(result)
        case "list":
            let offset = input["offset"]?.intValue ?? 0, limit = input["limit"]?.intValue ?? 100
            guard offset >= 0, (1...500).contains(limit),
                  input["offset"] == nil || input["offset"]?.intValue != nil,
                  input["limit"] == nil || input["limit"]?.intValue != nil,
                  input["descending"] == nil || input["descending"]?.boolValue != nil else { throw invalid }
            if let sort = input["sort"] {
                guard let name = sort.stringValue else { throw invalid }
                let schema = try field(name), reverse = input["descending"] == .bool(true)
                // Swift sort is stable. Keep immutable insertion order for equal values, nulls last.
                rows = try rows.map { (try DatasetValue($0[name],schema:schema),$0) }.sorted { a,b in
                    if a.0 == .missing || b.0 == .missing { return a.0 < b.0 }
                    return reverse ? a.0 > b.0 : a.0 < b.0
                }.map(\.1)
            }
            let selected = rows.dropFirst(offset).prefix(limit)
            // A column selection must not discard a row's local-only flag
            // before it has been checked. Never substitute a different row.
            guard !cloudAgent || selected.allSatisfy(AgentProjection.allowsCloud) else {
                throw ComponentAdapterError.denied
            }
            let page = selected.map(project)
            if legacy { return .object(["items":.array(page),"total":.int(rows.count),"revision":.int(revision)]) }
            return .object(["items":.array(page),"total":.int(rows.count),"revision":.int(revision),
                            "partial":.bool(offset > 0 || page.count < rows.count)])
        default: throw invalid
        }
    }
}
