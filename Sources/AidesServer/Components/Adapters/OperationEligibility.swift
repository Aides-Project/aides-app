import AidesCore
import Foundation

enum OperationEligibility {
    static func permits(_ op: CJ, _ caller: String) -> Bool {
        guard op["availability"]?.strings.contains(caller) == true, let e = op["execution"],
              let adapter = e["adapter"]?.text else { return false }
        if adapter == "host" { return HostContract.permits(op,caller) }
        if GoogleDriveContract.reference(op) != nil || GoogleDriveContract.reserves(e["url"]?.text) { return false }
        let effects = Set(op["effects"]?.strings ?? [])
        let read = effects.contains("read") && effects.isSubset(of: ["read","outbound"])
        switch caller {
        case "view": return true
        case "widget": return read && adapter != "mcp"
        case "script": return read && ["storage","http","files"].contains(adapter)
        case "automation":
            return read && ((["storage","javascript"].contains(adapter) && !effects.contains("outbound")) ||
                (adapter == "http" && e["method"]?.text == "GET" && e["refresh"] == .bool(true)))
        case "agent":
            if adapter == "http" {
                guard op["connection"] != nil || op["resources"]?.strings.isEmpty == false || e["bind"]?.strings.isEmpty == false else { return false }
                if e["method"]?.text == "GET" { return read }
                return op["verification"]?["id"] != nil || op["verification"]?["equals"]?.objectValue?.isEmpty == false
            }
            return ["storage","javascript","cli"].contains(adapter)
        default: return false
        }
    }

    static func validate(_ op: CJ, connector: CJ, modern: Bool, path: String) throws {
        guard let e = op["execution"], (op["availability"]?.strings ?? []).allSatisfy({ !modern || permits(op,$0) })
        else { throw StorageError("caller: \(path)/availability") }
        let at = path + "/execution"
        let features = ["slot","proposes","resourceFields","pagination","bind","fixed","map","errors","refresh","retries"]
        if !modern && features.contains(where: { e[$0] != nil }) { throw StorageError("version: \(at) requires 0.8.0") }
        if e["adapter"]?.text == "storage" && modern {
            let documents = e["action"]?.text == "documents"
            let slots = connector[documents ? "resources" : "datasets"]?.list ?? []
            guard let slot = e["slot"] == nil ? (slots.count == 1 ? slots.first : nil) : slots.first(where: { $0["id"] == e["slot"] })
            else { throw StorageError("operation: \(at)/slot") }
            if !documents {
                guard let collection = slot["collections"]?.list.first(where: { $0["id"] == e["collection"] }),
                      e["action"]?.text != "summary" || collection["schema"]?["properties"]?[e["field"]?.text ?? ""] != nil
                else { throw StorageError("operation: \(at)/collection") }
            }
        }
        for id in e["reads"]?.strings ?? [] {
            guard let child = connector["operations"]?.list.first(where: { $0["id"]?.text == id }), permits(child,"script")
            else { throw StorageError("operation: \(at)/reads") }
            if child["effects"]?.strings.contains("outbound") == true {
                guard op["effects"]?.strings.contains("outbound") == true, op["connection"] == child["connection"],
                      !modern || Set(child["resources"]?.strings ?? []).isSubset(of: op["resources"]?.strings ?? [])
                else { throw StorageError("operation: \(at)/reads") }
            }
        }
        if e["adapter"]?.text == "http" { try validateHTTP(op, execution:e, connector:connector, modern:modern, path:at) }
    }

    private static func validateHTTP(_ op:CJ, execution e:CJ, connector:CJ, modern:Bool, path:String) throws {
        let url = try e.field("url")
        if let account = op["connection"] {
            guard let origin = connector["connections"]?.list.first(where: { $0["id"] == account })?["origin"]?.stringValue,
                  url.hasPrefix(origin+"/") else { throw StorageError("operation: \(path)/url") }
        }
        let parts = try e["resourceFields"] == nil ? [] : e.packageArray("resourceFields",path)
        let bind = try e["bind"] == nil ? [] : e.packageArray("bind",path)
        for key in ["fixed","map","errors"] where e[key] != nil {
            guard let values = e[key]?.objectValue, values.count <= 64 else { throw StorageError("operation: \(path)/\(key)") }
        }
        let fixed = e["fixed"]?.objectValue ?? [:]
        let names = parts + bind + Array(fixed.keys)
        let fields = op["input"]?["properties"]
        guard parts.count <= 8, parts.isEmpty || op["resources"]?.list.count == 1,
              Set(names).count == names.count, names.allSatisfy({ key in
                  key.wholeMatch(of: /[a-zA-Z][a-zA-Z0-9_]{0,63}/) != nil && fields?[key] == nil &&
                  !["origin","directoryID","resource"].contains(key)
              }), bind.allSatisfy({connector["configuration"]?["properties"]?[$0] != nil}),
              fixed.values.allSatisfy({ ($0.stringValue?.utf16.count ?? 513) <= 512 })
        else { throw StorageError("operation: \(path)/bind") }
        if modern {
            var mapped = (e["query"]?.strings ?? []) + (e["body"]?.strings ?? [])
            if let match = e["ifMatch"]?.stringValue { mapped.append(match) }
            for part in url.components(separatedBy:"/") where part.contains("{") || part.contains("}") {
                guard part.wholeMatch(of: /\{[a-zA-Z][a-zA-Z0-9_]*\}/) != nil else { throw StorageError("operation: \(path)/url") }
                mapped.append(String(part.dropFirst().dropLast()))
            }
            guard mapped.allSatisfy({names.contains($0) || fields?[$0] != nil}) else { throw StorageError("operation: \(path)/url") }
        }
        let get = e["method"]?.text == "GET"
        if e["pagination"] != nil {
            for key in try e.packageArray("pagination",path) {
                guard get, e["query"]?.strings.contains(key) == true, fields?[key]?["type"]?.text == "integer",
                      (fields?[key]?["minimum"]?.intValue ?? 0) >= 1, (fields?[key]?["maximum"]?.intValue ?? 101) <= 100
                else { throw StorageError("operation: \(path)/pagination") }
            }
        }
        for (key,value) in e["map"]?.objectValue ?? [:] {
            guard key.wholeMatch(of: /[a-zA-Z][a-zA-Z0-9_]{0,63}/) != nil, key != "status",
                  op["output"]?["properties"]?[key] != nil, value.text.wholeMatch(of: /[A-Za-z_0-9-]+(?:\.[A-Za-z_0-9-]+){0,7}/) != nil
            else { throw StorageError("operation: \(path)/map") }
        }
        for (key,value) in e["errors"]?.objectValue ?? [:] {
            guard key.wholeMatch(of: /[45][0-9][0-9]/) != nil, ["denied","limit","failed","conflict","unavailable"].contains(value.text)
            else { throw StorageError("operation: \(path)/errors") }
        }
        if let value = e["retries"], !get || !(0...2).contains(value.intValue ?? -1) { throw StorageError("operation: \(path)/retries") }
        if let value = e["refresh"], !get || value != .bool(true) || !permits(op,"automation") || e["map"] == nil {
            throw StorageError("operation: \(path)/refresh")
        }
    }

    static func notices(_ connector:CJ, modern:Bool, path:String) throws {
        for (i,n) in try connector.entries("notices",path).enumerated() {
            let at = "\(path)/notices/\(i)"
            try n.fields("id slot collection dateField timeField zoneField titleField when",at)
            guard modern, let slot = connector["datasets"]?.list.first(where: {$0["id"] == n["slot"]}),
                  let schema = slot["collections"]?.list.first(where: {$0["id"] == n["collection"]})?["schema"]?["properties"],
                  n["dateField"] != nil, n["titleField"] != nil, n["when"] == nil || n["when"]?.objectValue != nil,
                  (n["when"]?.objectValue ?? [:]).keys.allSatisfy({schema[$0] != nil}),
                  ["dateField","timeField","zoneField","titleField"].allSatisfy({n[$0] == nil || schema[n[$0]?.text ?? ""]?["type"]?.text == "string"})
            else { throw StorageError("notice: \(at)") }
        }
    }
}
