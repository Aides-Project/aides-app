import Foundation
import JavaScriptCore

/// The platform's Intl implementation supplies Unicode tag canonicalization and CLDR
/// cardinal categories. Only built-in functions are called, with values as data.
package enum ComponentLanguage {
    /// Lookup order for canonical application and component tables. The caller
    /// supplies only the initial language for a workspace, or explicit preview
    /// preferences. Do not turn a missing Traditional Chinese entry into a
    /// Simplified Chinese one via a generic "zh" dictionary.
    package static func order(_ preferred: [String]) -> [String] {
        var result = [String]()
        func add(_ value: String) {
            if !result.contains(value) { result.append(value) }
        }
        for raw in preferred {
            let tag = raw.replacingOccurrences(of: "_", with: "-")
            guard tag.utf8.count <= 220,
                  tag.wholeMatch(of: /[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*/) != nil else { continue }
            let locale = Locale(components: Locale.Components(identifier: tag))
            let language = locale.language
            guard let base = language.languageCode?.identifier else { continue }
            add(locale.identifier(.bcp47))
            let script = language.script?.identifier
            if let script { add(base + "-" + script) }
            if base != "zh" || script != "Hant" { add(base) }
        }
        add("en")
        return result
    }

    package static func canonical(_ raw: String) -> String? {
        guard raw.utf8.count <= 220, raw.wholeMatch(of: /[a-zA-Z0-9-]+/) != nil,
              let context = JSContext(),
              let result = context.objectForKeyedSubscript("Intl")?.invokeMethod("getCanonicalLocales", withArguments: [raw]),
              result.isArray else { return nil }
        return result.atIndex(0)?.toString()
    }

    package static func plural(_ count: Double, tag: String) -> String {
        guard let context = JSContext(),
              let constructor = context.objectForKeyedSubscript("Intl")?.objectForKeyedSubscript("PluralRules"),
              let rules = constructor.construct(withArguments: [tag]),
              let result = rules.invokeMethod("select", withArguments: [count]), result.isString else { return "other" }
        return result.toString()
    }
}

package struct ComponentMessages: Sendable {
    package static let marker = "@l10n:"
    package static let minimumHost = "0.7.0"
    package let tables: [String:ComponentJSON]
    package init(_ tables: [String:ComponentJSON]) { self.tables = tables }

    private typealias Value = ComponentJSON
    private static func invalid(_ field: String) -> StorageError { StorageError("localization: " + field) }
    static func validKey(_ key: String) -> Bool {
        key.utf8.count <= 128 && key.wholeMatch(of: /[A-Za-z][A-Za-z0-9_-]*(?:\.[A-Za-z0-9_-]+)*/) != nil
    }
    private static func nonempty(_ value: Value) -> Bool {
        value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private static func parameters(_ value: Value, key: String) throws -> Set<String> {
        if let text = value.stringValue {
            let pattern = /\{([A-Za-z][A-Za-z0-9_]*)\}/
            guard nonempty(value), text.utf8.count <= 8192,
                  !text.replacing(pattern, with: "").contains(where: { "{}\0".contains($0) }) else { throw invalid(key) }
            return Set(text.matches(of: pattern).map { String($0.1) })
        }
        guard let forms = value.objectValue, let other = forms["other"], other.stringValue != nil,
              Set(forms.keys).isSubset(of: ["zero","one","two","few","many","other"]) else { throw invalid(key) }
        let names = try parameters(other, key: key)
        guard names.contains("count") else { throw invalid(key) }
        for v in forms.values {
            guard v.stringValue != nil, try parameters(v, key: key) == names else { throw invalid(key) }
        }
        return names
    }

    /// Folder imports and offline previews use the same data-only checks as archive installation.
    package static func preflight(_ files: [String:Data]) throws -> Self {
        var tables = [String:Value]()
        for (path,bytes) in files where path.hasPrefix("locales/") {
            guard path.hasSuffix(".json") else { throw invalid(path) }
            let tag = String(path.dropFirst(8).dropLast(5))
            tables[tag] = try ComponentJSONDocument.decode(bytes,path:path)
        }
        let result = Self(tables)
        guard let raw = files["component.json"] else {
            guard tables.isEmpty else { throw invalid("component.json") }
            return result
        }
        let manifest = try ComponentJSONDocument.decode(raw,path:"component.json")
        guard manifest["defaultLocale"] == nil else { throw invalid("defaultLocale") }
        var pages = [Value]()
        var definitions = [String:Value]()
        for caller in ["view","widget"] {
            for item in manifest[caller + "s"]?.arrayValue ?? [] {
                guard let path = item["entry"]?.stringValue, let bytes = files[path] else { throw invalid("entry") }
                let page = try ComponentJSONDocument.decode(bytes,path:path)
                try WidgetPresentation.validatePage(page, caller: caller, minimum: manifest["minAidesVersion"]?.stringValue)
                if NativePresentation.localized(page) || page["chat"] != nil || page["widgetPresentation"] != nil {
                    guard page["defaultLocale"] == nil else { throw invalid(path) }
                    try NativePresentation.validate(page)
                    pages.append(page)
                    definitions[path] = page
                }
            }
        }
        if !pages.isEmpty {
            let version = manifest["minAidesVersion"]?.stringValue ?? ""
            let interactive = pages.contains { $0["presentationVersion"]?.intValue == NativePresentation.interactiveVersion }
            if pages.contains(where: { !PlotPresentation.nodes($0).isEmpty }) {
                let core = version.prefix { $0 != "+" }
                let components = core.prefix { $0 != "-" }.split(separator: ".").compactMap { Int($0) }
                guard components.count == 3, !components.lexicographicallyPrecedes([0,8,1]),
                      components != [0,8,1] || !core.contains("-") else { throw invalid("minAidesVersion") }
            }
            let parts = version.split(separator:".")
            guard parts.count >= 3, let major = Int(parts[0]), let minor = Int(parts[1]),
                  major > 0 || (interactive ? (minor >= 8 && !version.hasPrefix("0.8.0-")) : (minor >= 7 && !version.hasPrefix("0.7.0-"))) else { throw invalid("minAidesVersion") }
        }
        let connectors = try ComponentConnectorPaths(manifest: manifest, files: files)
        if connectors.root == .current {
            guard let minimum = manifest["minAidesVersion"]?.stringValue,
                  try ComponentVersion.supports(minimum) else { throw invalid("minAidesVersion") }
        }
        if !pages.isEmpty {
            for (path, body) in connectors.definitions { definitions[path] = body }
        }
        for caller in ["view","widget"] {
            for item in manifest[caller + "s"]?.arrayValue ?? [] {
                guard let path = item["entry"]?.stringValue, let page = definitions[path], page["chat"] != nil else { continue }
                try ChatSummaryDeclaration.validate(page, entry: item, caller: caller, manifest: manifest, definitions: definitions)
            }
        }
        try result.validate(pages:pages, manifest:manifest, definitions:definitions)
        return result
    }

    /// Only fixed host enums are translated. Provider data and resource
    /// identities must never be interpreted as translation keys.
    package static let githubLabels = [
        "kind": ["Check", "Comment", "Checks", "Comments"],
        "status": ["empty", "forkEmpty", "partial", "denied", "patChecks", "expired",
                   "missing", "limit", "unavailable", "failed", "listPartial"]
    ]

    package static func githubInspection(_ page: ComponentJSON) -> Bool {
        guard NativePresentation.localized(page),
              page["dataSources"]?.arrayValue?.contains(where: { $0["operation"] == .string("open-pulls") }) == true
        else { return false }
        return page["actions"]?.arrayValue?.contains {
            $0["id"] == .string("inspect") && $0["operation"] == .string("inspect") &&
                $0["input"]?["number"] == .string("$row.number") && $0["input"]?["sha"] == .string("$row.sha") &&
                $0["input"]?["headSource"] == .string("$row.headSource")
        } == true
    }

    package static let botWidgetStates = ["ready","connecting","offline","paused","conflict"]

    package static func isBotWidgetStatus(_ op: ComponentJSON, profile: String) -> Bool {
        guard ["discord","telegram"].contains(profile), op["id"] == .string("status"),
              op["connection"] == .string(profile), op["availability"] == .array([.string("widget")]),
              let effects = op["effects"]?.arrayValue, effects.count == 2,
              effects.contains(.string("read")), effects.contains(.string("outbound")),
              let route = op["execution"], route["adapter"] == .string("host"), route["version"] == .number(1),
              route["capability"] == .string("service"), route["action"] == .string("read"),
              route["profile"]?["id"] == .string(profile) else { return false }
        return true
    }

    package static func driveLabels(_ profile: String) -> [String:[String]] {
        if profile == "webdav" {
            return ["status":["ok","empty","partial","restricted","rateLimited","unavailable","verified",
                              "pending","unknown","offline","unsupported"], "kind":["file","folder","error"]]
        }
        guard ["googledrive","onedrive","dropbox"].contains(profile) else { return [:] }
        return ["status":["ok","empty","partial","restricted","rateLimited","unavailable","verified","pending","unknown"],
                "kind":["external","managed","staged","directory"], "downloadable":["true","false"],
                "type":profile != "googledrive" ? ["file","folder","version"] : ["file","folder"]]
    }

    package func validate(pages: [ComponentJSON], manifest: ComponentJSON? = nil,
                          definitions: [String:ComponentJSON] = [:]) throws {
        let modern = pages.filter { NativePresentation.localized($0) }
        if modern.isEmpty && tables.isEmpty { return }
        guard !modern.isEmpty, let english = tables["en"]?.objectValue else { throw Self.invalid("en.json") }
        var signatures = [String:Set<String>]()
        for (key, value) in english {
            guard Self.validKey(key) else { throw Self.invalid(key) }
            signatures[key] = try Self.parameters(value, key: key)
        }
        // Names and built-in controls are displayed without template arguments.
        var labels = ["component.name", "component.description"]
        labels += ["previous_week","next_week","today","start_date","new_event","move_event","event_title",
                   "all_day_date","cancel","create_event","filter","no_results","no_visible_entries","copy","bool.true","bool.false"].map { "ui." + $0 }
        if modern.contains(where: Self.githubInspection) {
            for (group, fields) in Self.githubLabels {
                for field in fields {
                    let key = "ui." + group + "." + field
                    guard signatures[key]?.isEmpty == true else { throw Self.invalid(key) }
                }
            }
        }
        // Consent, opening Maps and approval wording always belong to the host.
        if modern.contains(where: MapControl.declared) {
            labels += ["search","geocode","query","from","to","walking","driving","route",
                       "latitude","longitude","select","center","choose","clear"].map { "ui.maps." + $0 }
        }
        for kind in ["view", "widget", "connector", "skill"] {
            for entry in manifest?[kind + "s"]?.arrayValue ?? [] {
                if let id = entry["id"]?.stringValue {
                    labels += [kind + "." + id + ".name", kind + "." + id + ".description"]
                    // The resource editor can display hints before any View is linked.
                    if kind == "connector" { labels.append("connector." + id + ".resourceHint") }
                }
            }
        }
        func linkedConnectors(_ collection: String) -> Set<String> {
            var links = Set<String>()
            for item in manifest?[collection]?.arrayValue ?? [] {
                guard let path = item["entry"]?.stringValue, let page = definitions[path],
                      NativePresentation.localized(page) else { continue }
                func connectors(_ field: String) -> [String] {
                    (item[field]?.arrayValue ?? []).compactMap { reference in
                        guard let ref = reference.stringValue, ref.hasPrefix("connector:") else { return nil }
                        return String(ref.dropFirst("connector:".count))
                    }
                }
                let required = connectors("requires")
                links.formUnion(required.isEmpty ? connectors("optionalRequires") : required)
            }
            return links
        }
        let viewLinks = linkedConnectors("views")
        let widgetLinks = linkedConnectors("widgets")
        var panelLabels = Set<String>()
        for connector in manifest?["connectors"]?.arrayValue ?? [] {
            guard let path = connector["entry"]?.stringValue, let definition = definitions[path] else { continue }
            // Connector setup is independent of the selected View. Only direct
            // field titles and help text go through ComponentConfiguration.
            for (_, field) in definition["configuration"]?["properties"]?.objectValue ?? [:] {
                for key in ["title", "description"] {
                    if let value = field[key], value.stringValue?.hasPrefix(Self.marker) == true {
                        try Self.walk(value, .message, signatures)
                    }
                }
            }
            guard let id = connector["id"]?.stringValue, viewLinks.contains(id) || widgetLinks.contains(id) else { continue }
            for op in definition["operations"]?.arrayValue ?? [] {
                if manifest?["id"] == .string("bot-channels"), widgetLinks.contains(id),
                   Self.isBotWidgetStatus(op, profile: id) {
                    panelLabels.formUnion(Self.botWidgetStates.map { "ui.status." + $0 })
                }
                if widgetLinks.contains(id), let route = AppleRoute.resolve(op, caller: "widget") {
                    panelLabels.formUnion(route.panelLabels(for: "widget"))
                }
                if let execution = op["execution"], execution["adapter"] == .string("host"),
                   execution["capability"] == .string("service"), let profile = execution["profile"]?["id"]?.stringValue,
                   let callers = op["availability"]?.arrayValue,
                   (viewLinks.contains(id) && callers.contains(.string("view"))) ||
                   (profile == "webdav" && widgetLinks.contains(id) && callers.contains(.string("widget"))) {
                    for (key,values) in Self.driveLabels(profile) {
                        panelLabels.formUnion(values.map { "ui." + key + "." + $0 })
                    }
                }
                guard viewLinks.contains(id), let route = AppleRoute.resolve(op, caller: "view") else { continue }
                panelLabels.formUnion(route.panelLabels(for: "view"))
                if route.operation == "templates" {
                    labels += ["ui.template_default","ui.template_clear","ui.template_next"]
                }
                for (key,values) in route.resultLabels {
                    labels += values.map { "ui." + key + "." + $0 }
                }
            }
        }
        labels += panelLabels
        for key in labels where signatures[key]?.isEmpty == false { throw Self.invalid(key) }
        for (tag, table) in tables {
            guard ComponentLanguage.canonical(tag) == tag, let fields = table.objectValue else { throw Self.invalid(tag) }
            if tag == "en" { continue }
            for (key, value) in fields {
                guard try Self.parameters(value, key: key) == signatures[key] else { throw Self.invalid(tag + "/" + key) }
            }
        }
        for page in modern {
            if let sample = try WidgetPresentation.parse(page) {
                try sample.validate(locales: tables)
            }
            try Self.walk(NativePresentation.livePage(page), .page, signatures)
        }
    }

    private enum Role { case page, control, column, columns, schema, properties, operation, message, data }
    private static func walk(_ value: Value, _ role: Role, _ signatures: [String:Set<String>], args: Set<String> = []) throws {
        if role == .message && !nonempty(value) { throw invalid("text") }
        if let text = value.stringValue, text.hasPrefix(marker) {
            let key = String(text.dropFirst(marker.count))
            guard role == .message, signatures[key] == args else { throw invalid(key) }
        }
        if let list = value.arrayValue {
            for item in list { try walk(item, role, signatures) }
        }
        guard let fields = value.objectValue else { return }
        var names = Set<String>()
        let type = fields["type"]?.stringValue ?? ""
        if role == .control {
            if let params = fields["arguments"] {
                guard type == "text", fields["fields"] == nil, fields["text"]?.stringValue?.hasPrefix(marker) == true,
                      let map = params.objectValue, (1...16).contains(map.count),
                      map.allSatisfy({ $0.key.wholeMatch(of: /[A-Za-z][A-Za-z0-9_]*/) != nil &&
                          $0.value.stringValue?.wholeMatch(of: /\$(state|row)\.[A-Za-z0-9_-]+/) != nil })
                else { throw invalid("arguments") }
                names = Set(map.keys)
            }
            if let labels = fields["optionLabels"] {
                guard ["picker","multiselect","segmented"].contains(type), let list = labels.arrayValue, list.count == fields["options"]?.arrayValue?.count
                else { throw invalid("optionLabels") }
                for label in list { try walk(label, .message, signatures) }
            }
        }
        for (k,v) in fields {
            var next = Role.data
            var params = Set<String>()
            switch role {
            case .page:
                if ["title","emptyState","errorState","accessibility"].contains(k) { next = .message }
                if k == "layout" { next = .control }
                if k == "configuration" { next = .schema }
                if ["actions","dataSources"].contains(k) { next = .operation }
            case .operation: if k == "name" { next = .message }
            case .schema:
                if ["title","description"].contains(k) { next = .message }
                if k == "properties" { next = .properties }
                if k == "items" { next = .schema }
            case .properties: next = .schema
            case .control:
                if k == "optionLabels" { continue }
                if ["title","accessibility"].contains(k) { next = .message }
                if k == "text", !["code","diff","icon","image"].contains(type) { next = .message; params = names }
                if k == "children" { next = .control }
                if k == "columns" { next = .columns }
            case .columns: next = .column
            case .column:
                if k == "label" { next = .message }
                if k == "unit" { next = .message; params = ["count"] }
                if k == "unitOne" { throw invalid(k) }
            default: break
            }
            try walk(v,next,signatures,args:params)
        }
    }
}

extension AppleRoute {
    /// Only these host-defined output values have a native label. The same
    /// names in another service, a filename or user content are ordinary data.
    package var resultLabels: [String:[String]] {
        switch profile {
        case "apple.numbers":
            guard ["inspect","cells","formula","format","sort"].contains(operation) else { return [:] }
            return ["kind":["text","number","boolean","date","empty"]]
        case "apple.pages", "apple.keynote":
            switch operation {
            case "templates", "inspect": return [:]
            case "open": return ["status":["opened"]]
            case "present", "next", "previous", "stop": return ["status":["playing","stopped"]]
            default:
                return ["status":["verified"],
                        "state":["local","cloudOnly","downloading","pendingUpload","synced","conflict","error","unknown"]]
            }
        default: return [:]
        }
    }
}
