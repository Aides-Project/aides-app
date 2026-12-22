import AidesCore
import Foundation

/// Only host file and format reads opt in. A picker change cannot trigger a
/// third-party request, a page action or an unrelated source refresh.
struct PageFileSources {
    private var handles = [String:String]()
    private var lists = Set<String>()

    init(_ page: ComponentPage, execution: (ComponentJSON) -> ComponentJSON?) {
        for source in page.sources {
            guard let op = execution(source) else { continue }
            if op.text("capability") == "file", op.text("action") == "list" {
                lists.insert(source.fieldID)
                continue
            }
            guard let path = source["input"]?["handle"]?.stringValue,
                  path.hasPrefix("$state."), path.components(separatedBy:".").count == 2 else { continue }
            handles[source.fieldID] = String(path.dropFirst("$state.".count))
        }
    }

    func changed(from previous: ComponentJSON, to fields: ComponentJSON) -> Set<String> {
        Set(handles.compactMap { id,key in fields[key] == previous[key] ? nil : id })
    }

    func shouldRead(_ id: String, fields: ComponentJSON) -> Bool {
        guard let key = handles[id] else { return true }
        return !fields.text(key).trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
    }

    /// A full reload issues new random handles. Never match a replacement
    /// file by name or send a stale handle alongside a fresh listing.
    func clearingPickers(_ nodes: [ComponentJSON], fields: ComponentJSON) -> ComponentJSON {
        guard !lists.isEmpty else { return fields }
        return nodes.reduce(fields) { state,node in
            let picker = node.text("type") == "picker" && lists.contains(node.text("source")) &&
                node.strings("fields").first == "handle"
            let next = picker ? state.updating(node.fieldID,.string("")) : state
            return clearingPickers(node.items("children"), fields:next)
        }
    }

    static func preservesSelection(_ op: ComponentJSON?) -> Bool {
        guard let op else { return false }
        if op.text("capability") == "format" { return true }
        return op.text("capability") == "file" && ["read","preview","list"].contains(op.text("action"))
    }
}
