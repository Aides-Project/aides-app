import AidesCore
import Foundation

/// Only translate fixed columns of the linked WebDAV service and its local
/// create receipt. Never resolve a message from arbitrary names or paths.
enum WebDAVDisplay {
    static func operations(_ definition: ComponentJSON, caller: String) -> Set<String> {
        let available = definition.items("operations").filter {
            $0.strings("availability").contains(caller) && $0["execution"]?["adapter"] == .string("host")
                && $0["execution"]?["version"]?.intValue == 1
        }
        let service = available.filter {
            $0["execution"]?["capability"] == .string("service") && $0["execution"]?["profile"]?.fieldID == "webdav"
        }
        guard !service.isEmpty else { return [] }
        let saves = available.filter {
            caller == "view" && $0["execution"]?["capability"] == .string("file") && $0["execution"]?["action"] == .string("create")
        }
        return Set((service + saves).map(\.fieldID))
    }

    static func preview(entry: String, files: [String:Data]) -> Set<String> {
        let caller = entry.hasPrefix("widgets/") ? "widget" : "view"
        guard let bytes = files["component.json"],
              let manifest = try? ComponentJSONDocument.decode(bytes,path:"component.json"),
              let page = manifest.items(caller + "s").first(where:{ $0.text("entry") == entry }) else { return [] }
        let required = page.strings("requires").filter { $0.hasPrefix("connector:") }
        let dependencies = required.isEmpty ? page.strings("optionalRequires").filter { $0.hasPrefix("connector:") } : required
        guard dependencies.count == 1,
              let connector = manifest.items("connectors").first(where:{ "connector:" + $0.fieldID == dependencies[0] }),
              let path = connector["entry"]?.stringValue, let data = files[path],
              let definition = try? ComponentJSONDocument.decode(data,path:path) else { return [] }
        return operations(definition,caller:caller)
    }
}

extension ComponentClient {
    func webDAVOperations(_ page: ComponentJSON) -> Set<String> {
        guard let id = page["connector"]?.stringValue,
              let connector = bindings.first(where:{ $0.fieldID == id }),
              connector.strings("resources") == ["dav"],
              page.flag("enabled"), bindings.contains(page), !pagePresentation(page).needsReview,
              let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
              let definition = package["connectors"]?[connector.text("entry")] else { return [] }
        return WebDAVDisplay.operations(definition,caller:page.text("kind")).intersection(connector.strings("operations"))
    }
}
