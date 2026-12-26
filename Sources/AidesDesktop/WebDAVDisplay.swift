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
            $0["execution"]?["capability"] == .string("service") && ["webdav","nextcloud"].contains($0["execution"]?["profile"]?.fieldID ?? "")
        }
        guard !service.isEmpty else { return [] }
        let saves = available.filter {
            caller == "view" && $0["execution"]?["capability"] == .string("file") && $0["execution"]?["action"] == .string("create")
        }
        return Set((service + saves).map(\.fieldID))
    }
}

extension ComponentClient {
    func webDAVOperations(_ page: ComponentJSON) -> Set<String> {
        guard let id = page["connector"]?.stringValue,
              let connector = bindings.first(where:{ $0.fieldID == id }),
              connector.strings("resources") == ["dav"] ||
                (connector.text("entry") == "nextcloud" && connector.items("resources").count == 1),
              page.flag("enabled"), bindings.contains(page), !pagePresentation(page).needsReview,
              let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
              let definition = package["connectors"]?[connector.text("entry")] else { return [] }
        return WebDAVDisplay.operations(definition,caller:page.text("kind")).intersection(connector.strings("operations"))
    }
}
