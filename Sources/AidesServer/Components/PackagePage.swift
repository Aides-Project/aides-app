import Foundation
import AidesCore

extension PackageContract {
    func validatePage(_ body: CJ, path:String, entry:CJ, caller:String, definitions:[String:CJ], manifest:CJ) throws {
        try body.fields(NativePresentation.pageFields,path)
        try NativePresentation.validate(body)
        try WidgetPresentation.validatePage(body, caller: caller, minimum: manifest["minAidesVersion"]?.stringValue)
        if !PlotPresentation.nodes(body).isEmpty, try Self.precedes(manifest.field("minAidesVersion"), "0.8.1") {
            throw StorageError("version: plots require a newer minimum host")
        }
        try body.packageString("title",path)
        guard let layout = body["layout"]?.arrayValue, !layout.isEmpty else { throw StorageError("layout: \(path)/layout") }
        let sources = try body.entries("dataSources",path)
        let actions = try body.entries("actions",path)
        guard sources.count <= 24, actions.count <= 24 else { throw StorageError("layout: " + path) }
        for ref in sources + actions {
            let at = path + "/" + (try ref.field("id"))
            try ref.fields("id operation input name",at)
            if let input = ref["input"], input.objectValue == nil { throw StorageError("object: \(at)/input") }
            try ref.packageString("operation",at)
        }
        var count = 0
        func visit(_ nodes:[CJ], depth:Int) throws {
            guard depth <= 8 else { throw StorageError("layout: " + path) }
            for node in nodes {
                count += 1
                guard count <= 200, (node["fields"]?.list.count ?? 0) <= 24 else { throw StorageError("layout: " + path) }
                if let asset = node["asset"], !asset.text.hasPrefix("assets/") || files[asset.text] == nil {
                    throw StorageError("missing: layout/asset")
                }
                if let ref = node["source"], !sources.contains(where: { $0["id"] == ref }) { throw StorageError("dependency: layout/source") }
                if let ref = node["action"], !actions.contains(where: { $0["id"] == ref }) { throw StorageError("dependency: layout/action") }
                if let children = node["children"] {
                    guard let array = children.arrayValue else { throw StorageError("layout: " + path) }
                    try visit(array, depth:depth+1)
                }
            }
        }
        try visit(layout,depth:0)
        try PageContract(page:body, path:path).validate(entry, caller:caller, definitions:definitions, manifest:manifest)
        try ChatSummaryDeclaration.validate(body, entry:entry, caller:caller, manifest:manifest,
                                            definitions:definitions, permits:OperationEligibility.permits)
    }
}

/// Mirrors cli/lib/page-contract.mts. Open output schemas are checked on
/// delivery. An explicit shape allows errors to be caught before install.
private struct PageContract {
    let page: CJ
    let path: String
    let any = CJ.object([:])

    func property(_ shape:CJ, _ field:String) -> CJ? {
        if shape["type"] == nil || (shape["type"]?.text == "object" &&
            shape["properties"] == nil && shape["additionalProperties"]?.boolValue != false) { return any }
        return shape["properties"]?[field]
    }

    func validate(_ entry:CJ, caller:String, definitions:[String:CJ], manifest:CJ) throws {
        func error(_ field:String) -> StorageError { StorageError("dependency: \(path)/\(field)") }
        let sources = page["dataSources"]?.list ?? []
        let actions = page["actions"]?.list ?? []
        let required = entry["requires"]?.strings.filter { $0.hasPrefix("connector:") } ?? []
        let dependencies = required.isEmpty ? entry["optionalRequires"]?.strings ?? [] : required
        let selected = (manifest["connectors"]?.list ?? []).filter { dependencies.contains("connector:" + ($0["id"]?.text ?? "")) }
        let targets = Set((manifest["views"]?.list ?? []).compactMap { $0["id"]?.stringValue })
        if let target = page["target"], !targets.contains(target.text) { throw error("target") }
        guard sources.isEmpty && actions.isEmpty || selected.count == 1 else { throw error("dataSources") }
        let operations = selected.flatMap { definitions[$0["entry"]?.text ?? ""]?["operations"]?.list ?? [] }
        if operations.contains(where: { $0["execution"]?["profile"]?["id"] == .string("apple.weather") }),
           !AppleRoute.acceptsWeatherPage(page) { throw error("dataSources") }
        var sourceShapes = [String:CJ](), actionShapes = [String:CJ]()
        var inputs = [(String,CJ,CJ,Bool)]()
        for (group,refs) in [("dataSources",sources),("actions",actions)] {
            let read = group == "dataSources"
            for (i,ref) in refs.enumerated() {
                guard let op = operations.first(where: { $0["id"] == ref["operation"] }),
                      let effects = op["effects"]?.strings, op["availability"]?.strings.contains(caller) == true,
                      let input = op["input"], let output = op["output"],
                      !read || (effects.contains("read") && Set(effects).isSubset(of:["read","outbound"]) &&
                                op["execution"]?["adapter"]?.text != "mcp") else { throw error("\(group)/\(i)/operation") }
                let maps = AppleRoute.resolve(op, caller: caller)?.profile == MapControl.profile
                guard maps == MapControl.declared(page), !maps || (caller == "view" && !read)
                else { throw error("layout/map") }
                if op["execution"]?["adapter"] == .string("host"),
                   op["execution"]?["capability"] == .string("format"),
                   let arguments = ref["input"] {
                    if input["properties"]?["params"]?["properties"]?["itemsKey"] != nil,
                       arguments["params"]?.stringValue != nil { throw error("\(group)/\(i)/input/params") }
                    do { _ = try FormatViewProjection(caller:caller, operation:op, input:arguments) }
                    catch _ { throw StorageError("dependency: \(path)/\(group)/\(i)/input/params/itemsKey") }
                }
                let id = try ref.field("id")
                if read { sourceShapes[id] = output } else { actionShapes[id] = output }
                inputs.append((group+"/"+id+"/input",ref["input"] ?? any,input,read))
            }
        }
        var state = (page["state"]?.objectValue ?? [:]).mapValues { _ in "" }
        for (name, spec) in page["configuration"]?["properties"]?.objectValue ?? [:] {
            state[name] = spec["type"]?.text
        }
        var origins = [String:[CJ]]()
        func visit(_ node:CJ, parent:CJ? = nil) throws {
            let type = try node.field("type")
            if NativePresentation.inputs.contains(type), let id = node["id"]?.text {
                switch type {
                case "slider": state[id] = "number"
                case "number": state[id] = node["integer"]?.boolValue == true ? "integer" : "number"
                case "dateRange","file": state[id] = "object"
                case "toggle": state[id] = "boolean"
                case "multiselect": state[id] = "array"
                default: state[id] = "string"
                }
            }
            if type == "plot" || type == "formula" {
                // A projection consumes a top-level response field. It does
                // not trigger its action or contribute a row input scope.
                let output = node["action"].flatMap { actionShapes[$0.text] }
                    ?? node["source"].flatMap { sourceShapes[$0.text] }
                guard let output, let key = node["fields"]?.strings.first, let field = property(output,key),
                      field["type"] == nil || field["type"]?.text == (type == "plot" ? "object" : "string")
                else { throw error("layout/fields") }
                return
            }
            if type == "navigation", !targets.contains(node["target"]?.text ?? "") { throw error("layout/target") }
            var scope = parent
            if let field = node["initialField"]?.stringValue, parent.flatMap({ property($0,field) }) == nil {
                throw error("layout/initialField")
            }
            if let output = type == "result" ? actionShapes[node["action"]?.text ?? ""] : sourceShapes[node["source"]?.text ?? ""] {
                let rows:CJ
                if let key = node["itemsKey"]?.text {
                    guard let value = property(output,key), value["type"] == nil || value["type"]?.text == "array" else {
                        throw error("layout/itemsKey")
                    }
                    rows = value
                } else { rows = output["properties"]?["items"] ?? output }
                let row = rows["type"]?.text == "array" ? rows["items"] ?? any : rows
                if ["list","table","calendar"].contains(type) { scope = row }
                // ComponentRenderer checks the response before the first row for
                // single-value displays. Never merge the header into row scope.
                let fields = node["fields"]?.strings ?? []
                let header = page["presentationVersion"]?.intValue == NativePresentation.interactiveVersion &&
                    output["properties"]?["items"]?["type"]?.text == "array" &&
                    ["text","stat","badge","tag","code","diff"].contains(type)
                for key in fields {
                    if header, let top = property(output,key) {
                        guard fields.count == 1, ["string","integer","number","boolean"].contains(top["type"]?.text ?? "")
                        else { throw error("layout/fields/"+key) }
                    } else if property(row,key) == nil { throw error("layout/fields/"+key) }
                }
            }
            if type != "result", let id = node["action"]?.stringValue { origins[id,default:[]].append(scope ?? .null) }
            if let id = node["createAction"]?.stringValue {
                let keys = ["id","date","title"].map { ($0,CJ.object(["type":.string("string")])) }
                origins[id,default:[]].append(.object(["type":.string("object"),"properties":.object(Dictionary(uniqueKeysWithValues:keys))]))
            }
            for child in node["children"]?.list ?? [] { try visit(child,parent:scope) }
        }
        for node in page["layout"]?.list ?? [] { try visit(node) }

        var action = ""
        func check(_ value:CJ, _ spec:CJ, _ field:String, _ read:Bool) throws {
            let invalid = error(field)
            let expected = spec["type"]?.text
            if let token = value.stringValue, token.hasPrefix("$") {
                let parts = token.components(separatedBy:".")
                guard parts.count == (parts.first == "$data" ? 3 : 2), !parts.contains("") else { throw invalid }
                let name = parts[1]
                let actual:String?
                switch parts.first {
                case "$state" where state[name] != nil: actual = state[name]
                case "$new" where !read && name == "id" && page["presentationVersion"]?.intValue == 4: actual = "string"
                case "$row" where !read:
                    let rows = origins[action] ?? []
                    guard !rows.isEmpty, rows.allSatisfy({ $0 != .null && property($0,name) != nil }) else { throw invalid }
                    actual = rows.first.flatMap { property($0,name)?["type"]?.text }
                case "$data" where !read:
                    guard let source = sourceShapes[name], let shape = property(source,parts[2]) else { throw invalid }
                    actual = shape["type"]?.text
                case "$result" where !read:
                    guard let shape = actions.filter({ $0["id"]?.text != action }).compactMap({ actionShapes[$0["id"]?.text ?? ""] }).compactMap({ property($0,name) }).first else { throw invalid }
                    actual = shape["type"]?.text
                default: throw invalid
                }
                if let actual, !actual.isEmpty, let expected,
                   actual != expected && !(actual == "integer" && expected == "number") { throw invalid }
            } else if let dict = value.objectValue {
                guard expected == nil || expected == "object", Set(spec["required"]?.strings ?? []).isSubset(of:dict.keys) else { throw invalid }
                for (key,item) in dict {
                    guard let child = property(spec,key) else { throw error(field+"/"+key) }
                    try check(item,child,field+"/"+key,read)
                }
            } else if let items = value.arrayValue {
                guard expected == nil || expected == "array", items.count >= (spec["minItems"]?.intValue ?? 0),
                      items.count <= (spec["maxItems"]?.intValue ?? 10000) else { throw invalid }
                for (index,item) in items.enumerated() { try check(item,spec["items"] ?? any,field+"/\(index)",read) }
            } else if expected != nil {
                do { try ComponentSchema.check(value,spec) } catch { throw invalid }
            }
        }
        for (field,value,spec,read) in inputs {
            action = field.components(separatedBy:"/")[1]
            try check(value,spec,field,read)
        }
    }
}
