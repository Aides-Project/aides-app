import Foundation
import AidesCore

typealias CJ = ComponentJSON
extension ComponentJSON {
    var text: String { stringValue ?? "" }
    var list: [CJ] { arrayValue ?? [] }
    var strings: [String] { list.compactMap(\.stringValue) }
    var uuid: UUID? { stringValue.flatMap(UUID.init(uuidString:)) }
    static func id(_ id: UUID) -> Self { .string(id.uuidString) }
    static func int(_ n: Int) -> Self { .number(Double(n)) }
    func field(_ key: String) throws -> String {
        guard let value = self[key]?.stringValue, !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw StorageError("string: \(key)")
        }
        return value
    }
    func identifier(_ key: String) throws -> UUID {
        guard let id = self[key]?.uuid else { throw StorageError("id: \(key)") }
        return id
    }
    func fields(_ allowed: String, _ path: String) throws {
        guard let dict = objectValue else { throw StorageError("object: \(path)") }
        let set = Set(allowed.components(separatedBy:" "))
        if let name = dict.keys.sorted().first(where: { !set.contains($0) }) { throw StorageError("unknownField: \(path)/\(name)") }
    }
    func entries(_ name: String, _ path: String) throws -> [CJ] {
        guard let value = self[name] else { return [] }
        guard let array = value.arrayValue else { throw StorageError("array: \(path)/\(name)") }
        var ids = Set<String>()
        for (i,e) in array.enumerated() {
            guard let id = e["id"]?.stringValue, PackageContract.validID(id) else { throw StorageError("id: \(path)/\(name)/\(i)/id") }
            guard ids.insert(id).inserted else { throw StorageError("duplicate: \(path)/\(name)/\(i)/id") }
        }
        return array
    }
}

struct PackageContract {
    let files: [String:Data]
    static func validID(_ id:String) -> Bool { id.wholeMatch(of: /[a-z][a-z0-9_-]{0,63}/) != nil }

    static func version(_ s: String) throws -> [Int] {
        guard s.wholeMatch(of: /(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?/) != nil else { throw StorageError("version") }
        let numbers = s.prefix { $0 != "-" && $0 != "+" }.split(separator:".").compactMap { Int($0) }
        guard numbers.count == 3 else { throw StorageError("version") }
        return numbers
    }
    func validate() throws -> (ComponentManifest,[String:CJ]) {
        guard (1...128).contains(files.count), files.values.reduce(0, { $0+$1.count }) <= 4_194_304,
              Set(files.keys.map { $0.lowercased() }).count == files.count,
              files.allSatisfy({ ComponentArchive.valid($0.key) && $0.value.count <= 524288 }) else { throw StorageError("path: package") }
        let root = "component.json#"
        func read(_ path:String, _ location: String) throws -> Data {
            guard let bytes = files[path] else { throw StorageError("missing: \(location)") }
            guard !bytes.isEmpty, String(data:bytes,encoding:.utf8) != nil else { throw StorageError("text: \(path)") }
            return bytes
        }
        var manifest = try JSONDecoder().decode(CJ.self,from:read("component.json","component.json"))
        try manifest.fields("$schema schemaVersion version minAidesVersion id name description icon keywords license homepage configuration connectors skills views widgets",root)
        guard manifest["schemaVersion"]?.intValue == 1 else { throw StorageError("schemaVersion: component.json#/schemaVersion") }
        guard Self.validID(manifest["id"]?.text ?? "") else { throw StorageError("id: component.json#/id") }
        for k in ["minAidesVersion","version"] {
            guard let parts = try? Self.version(manifest.field(k)), k != "minAidesVersion" || ![0,5,0].lexicographicallyPrecedes(parts)
            else { throw StorageError("version: \(root)/\(k)") }
        }
        _ = try manifest.field("name")
        var allowed:Set<String> = ["component.json"]
        var aliases = Set<String>()
        let groups = ["connectors","skills","views","widgets"]
        for group in groups {
            for entry in try manifest.entries(group,root) { aliases.insert(String(group.dropLast()) + ":" + (try entry.field("id"))) }
        }
        guard !aliases.isEmpty else { throw StorageError("empty: \(root)") }
        var definitions = [String:CJ]()
        for group in groups {
            var values = manifest[group]?.list ?? []
            for (i,item) in values.enumerated() {
                let at = "\(root)/\(group)/\(i)"
                try item.fields("id name entry description icon aliases examples requires optionalRequires",at)
                for key in ["requires","optionalRequires"] {
                    guard (item[key]?.list ?? []).allSatisfy({ aliases.contains($0.text) }) else { throw StorageError("dependency: \(at)/\(key)") }
                }
                let path = try item.field("entry"), id = try item.field("id")
                let prefix = group == "connectors" ? "connector" : group
                guard path.hasPrefix(prefix+"/"), !path.contains(".."),
                      group == "skills" ? path == "skills/\(id)/SKILL.md" : path.hasSuffix(".json") else { throw StorageError("path: \(at)/entry") }
                guard allowed.insert(path).inserted else { throw StorageError("duplicate: \(at)/entry") }
                let data = try read(path,at+"/entry")
                if group == "skills" {
                    let parts = String(decoding:data,as:UTF8.self).replacingOccurrences(of:"\r\n",with:"\n").components(separatedBy:"---\n")
                    guard data.count <= 32768, parts.count >= 3, parts[0].isEmpty, !parts[2].trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { throw StorageError("skill: \(path)") }
                    var fields = item.objectValue ?? [:]
                    for k in ["name","description"] {
                        guard let line = parts[1].components(separatedBy:"\n").first(where: { $0.hasPrefix(k+":") }),
                              !line.dropFirst(k.count+1).trimmingCharacters(in:.whitespaces).isEmpty else { throw StorageError("skill: \(path)") }
                        if fields[k] == nil { fields[k] = .string(line.dropFirst(k.count+1).trimmingCharacters(in:.whitespaces)) }
                    }
                    values[i] = .object(fields)
                    allowed.formUnion(files.keys.filter { $0.hasPrefix("skills/\(id)/references/") && $0.hasSuffix(".md") })
                } else {
                    _ = try item.field("name")
                    let body = try JSONDecoder().decode(CJ.self,from:data)
                    if group == "connectors" {
                        try body.fields("configuration connections resources datasets operations events automations",path+"#")
                        for name in ["connections","resources","datasets","events","automations"] { _ = try body.entries(name,path+"#") }
                        for (j,op) in try body.entries("operations",path+"#").enumerated() {
                            let loc = "\(path)#/operations/\(j)"
                            try op.fields("id name description examples input output resources connection effects availability execution verification limits",loc)
                            _ = try op.field("name")
                            guard let execution = op["execution"], let adapter = execution["adapter"]?.stringValue,
                                  ["http","files","storage","javascript","cli","mcp","browser"].contains(adapter)
                            else { throw StorageError("adapter: \(loc)/execution/adapter") }
                            try execution.fields("adapter method url query body select resultKey ifMatch script reads program arguments action name collection field tool schemaDigest",loc+"/execution")
                            guard op["input"]?.objectValue != nil, op["output"]?.objectValue != nil,
                                  op["effects"]?.arrayValue?.allSatisfy({ ["read","create","update","delete","execute","outbound"].contains($0.text) }) == true,
                                  op["availability"]?.arrayValue?.allSatisfy({ ["agent","view","widget","automation","script"].contains($0.text) }) == true else { throw StorageError("operation: \(loc)") }
                            if adapter == "javascript" {
                                let script = try execution.field("script")
                                guard script.hasPrefix("connector/scripts/"), script.hasSuffix(".js") else { throw StorageError("path: \(loc)/execution/script") }
                                _ = try read(script,loc+"/execution/script")
                                allowed.insert(script)
                            }
                        }
                    } else {
                        try body.fields("title layout dataSources state actions navigation configuration emptyState errorState accessibility size refresh target",path+"#")
                        _ = try body.field("title")
                        guard let controls = body["layout"]?.arrayValue, !controls.isEmpty else { throw StorageError("layout: \(path)#/layout") }
                        try Self.controls(controls)
                    }
                    definitions[path] = body
                }
            }
            if group == "skills", var fields = manifest.objectValue, !values.isEmpty {
                fields[group] = .array(values)
                manifest = .object(fields)
            }
        }
        for name in files.keys where !allowed.contains(name) {
            guard name.wholeMatch(of: /licenses\/[A-Za-z0-9_.-]+\.txt|assets\/[A-Za-z0-9_.-]+\.png/) != nil else { throw StorageError("undeclared: \(name)") }
        }
        return (try JSONDecoder().decode(ComponentManifest.self,from:JSONEncoder().encode(manifest)),definitions)
    }

    private static func controls(_ nodes:[CJ]) throws {
        for node in nodes {
            try node.fields("type id title text source fields children action options asset target visibleWhen accessibility","layout")
            guard ["stack","row","group","text","icon","image","markdown","list","table","stat","form","input","toggle","picker","chart","calendar","code","diff","button","navigation"].contains(try node.field("type")) else { throw StorageError("layout: type") }
            try controls(node["children"]?.list ?? [])
        }
    }
}
