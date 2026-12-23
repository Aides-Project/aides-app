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
    func packageString(_ key:String,_ path:String) throws {
        guard (try? field(key)) != nil else { throw StorageError("string: \(path)/\(key)") }
    }

    func packageArray(_ key:String,_ path:String, choices:Set<String>? = nil) throws -> [String] {
        guard let array = self[key]?.arrayValue, let values = self[key]?.strings, array.count == values.count,
              values.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && (choices?.contains($0) ?? true) })
        else { throw StorageError("array: \(path)/\(key)") }
        return values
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
        let base = s.prefix { $0 != "+" }
        if let dash = base.firstIndex(of:"-") {
            for identifier in base[base.index(after:dash)...].split(separator:".") {
                if identifier.count > 1, identifier.first == "0", identifier.allSatisfy(\.isNumber) {
                    throw StorageError("version")
                }
            }
        }
        let numbers = s.prefix { $0 != "-" && $0 != "+" }.split(separator:".").compactMap { Int($0) }
        guard numbers.count == 3 else { throw StorageError("version") }
        return numbers
    }

    static func supports(_ minimum: String, host: String = HostCapability.componentVersion) throws -> Bool {
        try !precedes(host, minimum)
    }

    /// Build metadata is not part of precedence. Compare numeric prerelease
    /// identifiers by length before ASCII order so large identifiers cannot overflow.
    static func precedes(_ current:String, _ proposed:String) throws -> Bool {
        let left = try version(current)
        let right = try version(proposed)
        if left != right { return left.lexicographicallyPrecedes(right) }
        func identifiers(_ value:String) -> [Substring] {
            let core = value.prefix { $0 != "+" }
            guard let dash = core.firstIndex(of:"-") else { return [] }
            return core[core.index(after:dash)...].split(separator:".")
        }
        let a = identifiers(current), b = identifiers(proposed)
        if a.isEmpty || b.isEmpty { return !a.isEmpty && b.isEmpty }
        for (x,y) in zip(a,b) where x != y {
            let nx = x.allSatisfy(\.isNumber), ny = y.allSatisfy(\.isNumber)
            if nx != ny { return nx }
            if nx, x.utf8.count != y.utf8.count { return x.utf8.count < y.utf8.count }
            return x.utf8.lexicographicallyPrecedes(y.utf8)
        }
        return a.count < b.count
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
        var manifest = try PackageJSON.decode(read("component.json","component.json"),path:"component.json")
        try manifest.fields("$schema schemaVersion version minAidesVersion id name description icon keywords license homepage configuration connectors skills views widgets",root)
        guard manifest["schemaVersion"]?.intValue == 1 else { throw StorageError("schemaVersion: component.json#/schemaVersion") }
        guard Self.validID(manifest["id"]?.text ?? "") else { throw StorageError("id: component.json#/id") }
        for k in ["minAidesVersion","version"] {
            guard let required = manifest[k]?.stringValue, (try? Self.version(required)) != nil,
                  k != "minAidesVersion" || (try? Self.supports(required)) == true
            else { throw StorageError("version: \(root)/\(k)") }
        }
        try manifest.packageString("name",root)
        for key in ["$schema","description","icon","license","homepage"] where manifest[key] != nil {
            try manifest.packageString(key,root)
        }
        if manifest["keywords"] != nil { _ = try manifest.packageArray("keywords",root) }
        if let config = manifest["configuration"] { try PackageSchema.validate(config,path:root+"/configuration") }
        var allowed:Set<String> = ["component.json"]
        var aliases = Set<String>()
        let groups = ["connectors","skills","views","widgets"]
        for group in groups {
            for entry in try manifest.entries(group,root) { aliases.insert(String(group.dropLast()) + ":" + (try entry.field("id"))) }
        }
        guard !aliases.isEmpty else { throw StorageError("empty: \(root)") }
        var definitions = [String:CJ]()
        var localizedPages = [CJ]()
        var locales = [String:CJ]()
        for path in files.keys where path.hasPrefix("locales/") {
            guard path.hasSuffix(".json") else { throw StorageError("path: " + path) }
            let locale = String(path.dropFirst(8).dropLast(5))
            let table = try PackageJSON.decode(read(path,path),path:path)
            locales[locale] = table
            definitions[path] = table
            allowed.insert(path)
        }
        for group in groups {
            var values = manifest[group]?.list ?? []
            for (i,item) in values.enumerated() {
                let at = "\(root)/\(group)/\(i)"
                try item.fields("id name entry description icon aliases examples requires optionalRequires",at)
                if group != "skills" || item["name"] != nil { try item.packageString("name",at) }
                for key in ["description","icon"] where item[key] != nil { try item.packageString(key,at) }
                for key in ["aliases","examples","requires","optionalRequires"] where item[key] != nil {
                    _ = try item.packageArray(key,at)
                }
                for key in ["requires","optionalRequires"] {
                    guard (item[key]?.list ?? []).allSatisfy({ aliases.contains($0.text) }) else { throw StorageError("dependency: \(at)/\(key)") }
                }
                let path = item["entry"]?.text ?? "", id = try item.field("id")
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
                    let body = try PackageJSON.decode(data,path:path)
                    if let config = body["configuration"] { try PackageSchema.validate(config,path:path+"#/configuration") }
                    if group == "connectors" {
                        try body.fields("configuration connections resources datasets operations events automations notices",path+"#")
                        try OAuthServiceProfile.validateConnector(body, entry: id)
                        try GoogleDriveContract.validate(body,entry:id,minimum:manifest.field("minAidesVersion"))
                        for name in ["connections","resources","events","automations"] { _ = try body.entries(name,path+"#") }
                        try PackageSchema.datasets(body,path:path+"#",minimum:manifest.field("minAidesVersion"))
                        let modern = try !Self.precedes(manifest.field("minAidesVersion"),"0.8.0")
                        try OperationEligibility.notices(body, modern:modern, path:path+"#")
                        for (j,op) in try body.entries("operations",path+"#").enumerated() {
                            let loc = "\(path)#/operations/\(j)"
                            try op.fields("id name description aliases keywords examples input output resources connection effects availability execution verification limits",loc)
                            try op.packageString("name",loc)
                            for key in ["input","output","execution"] where op[key]?.objectValue == nil {
                                throw StorageError("object: \(loc)/\(key)")
                            }
                            _ = try op.packageArray("effects",loc,choices:["read","create","update","delete","execute","outbound"])
                            _ = try op.packageArray("availability",loc,choices:["agent","view","widget","automation","script"])
                            try PackageSchema.validate(op["input"],path:loc+"/input")
                            try PackageSchema.validate(op["output"],path:loc+"/output")
                            guard let execution = op["execution"], let adapter = execution["adapter"]?.stringValue,
                                  ["http","files","storage","javascript","cli","mcp","browser","host"].contains(adapter)
                            else { throw StorageError("adapter: \(loc)/execution/adapter") }
                            try ComponentExecutionContract.validate(op, in:body, path:loc, minimum:manifest.field("minAidesVersion"))
                            try OperationEligibility.validate(op,connector:body,modern:modern,path:loc)
                            if adapter == "javascript" {
                                let script = try execution.field("script")
                                guard script.hasPrefix("connector/scripts/"), script.hasSuffix(".js") else { throw StorageError("path: \(loc)/execution/script") }
                                let bytes = try read(script,loc+"/execution/script")
                                guard !String(decoding:bytes,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                                else { throw StorageError("string: " + script) }
                                allowed.insert(script)
                            }
                        }
                    } else {
                        let localized = NativePresentation.localized(body)
                        if localized { localizedPages.append(body) }
                        if body["presentationVersion"] != nil,
                           try Self.precedes(manifest.field("minAidesVersion"), body["presentationVersion"]?.intValue == NativePresentation.interactiveVersion ? "0.8.0" : localized ? ComponentMessages.minimumHost : NativePresentation.minimumHost) {
                            throw StorageError("version: presentation requires a newer minimum host")
                        }
                        try validatePage(body,path:path+"#",entry:item,caller:String(group.dropLast()),definitions:definitions,manifest:manifest)
                    }
                    definitions[path] = body
                }
            }
            if group == "skills", var fields = manifest.objectValue, !values.isEmpty {
                fields[group] = .array(values)
                manifest = .object(fields)
            }
        }
        try ComponentMessages(locales).validate(pages: localizedPages, manifest: manifest, definitions: definitions)
        for name in files.keys where !allowed.contains(name) {
            guard name.wholeMatch(of: /licenses\/[A-Za-z0-9_.-]+\.txt|assets\/[A-Za-z0-9_.-]+\.png/) != nil else { throw StorageError("undeclared: \(name)") }
        }
        return (try JSONDecoder().decode(ComponentManifest.self,from:JSONEncoder().encode(manifest)),definitions)
    }
}
