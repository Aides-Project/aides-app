import AidesCore
import Foundation

/// A filter changes only visibility. Every proposal starts from the entire
/// reviewed selection, including choices currently outside the search.
struct ComponentFeatureChoices {
    let row: ComponentJSON
    let item: ComponentJSON

    var name: String { ComponentActivationCopy.name(row, item: item) }
    var options: [ComponentJSON] { row.items("options") }
    var isSource: Bool { row.text("kind") == "connector" }
    var switchedOff: Bool { row.text("status") == "disabled" }
    var selected: Set<String> { switchedOff ? [] : Set(row.strings("selected")) }

    func label(_ option: ComponentJSON) -> String {
        let title = option.fieldName
        let copy = item.componentCopy
        if title.hasPrefix(ComponentMessages.marker) {
            return copy.message(String(title.dropFirst(ComponentMessages.marker.count))) ?? option.fieldID
        }
        // Only exact operation names from this installation's declaration can
        // use the legacy vocabulary. Never translate account or binding names.
        guard isSource, !option.fieldID.isEmpty,
              item["connectors"]?[row.text("entry")]?.items("operations").contains(where: {
                  $0.fieldID == option.fieldID && $0["name"] == .string(title)
              }) == true else { return title }
        let key = "op." + option.fieldID
        let display: String
        if copy.tables["en"]?[key] == .string(title), let translated = copy.message(key) {
            display = translated
        } else {
            let legacy = "component.operation." + title
            let translated = L10n.lookup(legacy)
            display = translated == legacy ? title : translated
        }
        // Retain the cost warning in both versions of this legacy title.
        switch display {
        case "Generate candidates · may use credits": return "Generate candidates (may use credits)"
        case "生成候选方案 · 可能消耗额度": return "生成候选方案（可能消耗额度）"
        default: return display
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || name.localizedStandardContains(query)
    }

    func filtered(_ query: String) -> [ComponentJSON] {
        matches(query) ? options : options.filter {
            label($0).localizedStandardContains(query) ||
                (!$0.fieldName.hasPrefix(ComponentMessages.marker) && $0.fieldName.localizedStandardContains(query))
        }
    }

    func visible(_ query: String) -> Bool {
        matches(query) || !filtered(query).isEmpty
    }

    func selecting(_ option: ComponentJSON, enabled: Bool) -> ComponentJSON {
        var result = selected
        if enabled { result.insert(option.fieldID) } else { result.remove(option.fieldID) }
        return .array(result.sorted().map(ComponentJSON.string))
    }

    var editable: Bool {
        if ["binding", "expired", "projectRestricted", "unavailable", "definition"].contains(row.text("reason")) {
            return false
        }
        if switchedOff && row["binding"] != nil {
            return row.flag("canResume") || row.flag("shouldDisable")
        }
        return true
    }

    /// Resolve network and command destinations only from the matching
    /// declaration. Never reveal request paths, parameters or user input.
    func targets(for operationIDs: Set<String>) -> [String] {
        guard let definition = item["connectors"]?[row.text("entry")] else { return [] }
        var result = [String]()
        for operation in definition.items("operations") where operationIDs.contains(operation.fieldID) {
            let execution = operation["execution"]
            let connection = definition.items("connections").first { $0["id"] == operation["connection"] }
            let address = execution?["url"]?.stringValue ?? connection?["origin"]?.stringValue
            if let address, let url = URL(string: address), let host = url.host, let scheme = url.scheme {
                let origin = scheme + "://" + host + (url.port.map { ":\($0)" } ?? "")
                if !result.contains(origin) { result.append(origin) }
            }
            if let program = execution?["program"]?.stringValue, !program.isEmpty, !result.contains(program) {
                result.append(program)
            }
        }
        return result
    }

    /// An operation selection, configuration, or data choice belongs to
    /// precisely one source. Preserve independent drafts in other rows.
    func selectingBinding(_ binding: ComponentJSON?, in intent: ComponentJSON) -> ComponentJSON {
        let key = row.activationKey
        var next = intent
        func set(_ map: String, _ id: String, _ value: ComponentJSON?) {
            let fields = (next[map] ?? .object([:])).updating(id, value)
            next = next.updating(map, fields == .object([:]) ? nil : fields)
        }
        if isSource {
            for field in ["operations", "datasets", "sources"] { set(field, row.text("entry"), nil) }
        }
        for field in ["enabled", "configurations"] { set(field, key, nil) }
        let choice = binding.map { ComponentJSON.object(($0.objectValue ?? [:]).filter { ["id", "version"].contains($0.key) }) }
        set("bindings", key, choice)
        return next
    }

    /// A source selection by itself is just navigation. The host may
    /// remember a *new* pending choice, but it cannot silently replace an
    /// existing grant that still needs authorization. A denied operation can
    /// also retire an old grant, in which case shouldDisable is authoritative.
    static func unresolved(_ rows: [ComponentJSON], intent: ComponentJSON) -> [ComponentJSON] {
        rows.filter { row in
            let requested = intent["enabled"]?[row.activationKey] != nil ||
                (row.text("kind") == "connector" && intent["operations"]?[row.text("entry")] != nil)
            guard requested, !row.flag("shouldDisable"), row.text("status") != "ready" else { return false }
            return row["binding"] != nil || row.text("status") == "review" || row.text("reason") == "binding"
        }
    }

    static func joinAction(_ rows: [ComponentJSON]) -> String {
        // A ready, unchanged entry can still have an unverified binding.
        // Only promise activation when the preview actually proposes it.
        if rows.contains(where: { $0.text("status") == "ready" && !$0.flag("unchanged") && !$0.flag("shouldDisable") }) {
            return ccText("Add and enable", "加入并启用")
        }
        if rows.contains(where: { $0.text("status") == "needsChoice" }) {
            return ccText("Add and continue setup", "加入并继续设置")
        }
        return L10n.text("Add to Area")
    }
}
