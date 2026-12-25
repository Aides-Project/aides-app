import AidesCore
import Foundation

extension CloudflareBinding {
    /// Offline preview has no grant and never submits actions. Use the
    /// declared route only for translating host-owned status values.
    static func preview(entry: String, files: [String:Data]) -> Set<String>? {
        let caller = entry.hasPrefix("widgets/") ? "widget" : "view"
        guard let bytes = files["component.json"],
              let manifest = try? ComponentJSONDocument.decode(bytes,path:"component.json"),
              let page = manifest.items(caller + "s").first(where:{ $0.text("entry") == entry }),
              page.strings("requires").filter({ $0.hasPrefix("connector:") }) == ["connector:cloudflare"],
              let connector = manifest.items("connectors").first(where:{ $0.fieldID == CloudflareConnection.entry }),
              let path = connector["entry"]?.stringValue, let data = files[path],
              let definition = try? ComponentJSONDocument.decode(data,path:path),
              CloudflareConnection.matches(definition.items("connections")) else { return nil }
        return Set(definition.items("operations").filter {
            declared($0) && $0.strings("availability").contains(caller)
        }.map(\.fieldID))
    }

    static func labels(_ node: ComponentJSON, page: ComponentPage, action: String?,
                       operations: Set<String>?) -> [String:[String]]? {
        guard let operations, page.localized, node.strings("fields").contains("status") else { return nil }
        let source: ComponentJSON?
        switch node.text("type") {
        case "result" where node.text("itemsKey") == "summary":
            guard let action, action == node.text("action") else { return nil }
            source = page.action(action)
        case "text","badge","tag":
            source = page.sources.first { $0.fieldID == node.text("source") }
        default: return nil
        }
        guard let operation = source?["operation"]?.stringValue, operations.contains(operation) else { return nil }
        if operation == "status" { return ["status":["connected","expired","unavailable"]] }
        return ["status":["ok","empty","partial","restricted","unavailable","rateLimited","accepted","verified","observed"]]
    }
}

extension ComponentClient {
    /// nil leaves unrelated components alone. An empty set locks a Cloudflare
    /// page whose account, binding version or review is no longer current.
    func cloudflareOperations(_ page: ComponentJSON) -> Set<String>? {
        guard let id = page["connector"]?.stringValue, let connector = bindings.first(where:{ $0.fieldID == id }),
              connector.text("entry") == CloudflareConnection.entry else { return nil }
        guard page.flag("enabled"), bindings.contains(page), !pagePresentation(page).needsReview,
              let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
              let definition = package["connectors"]?[CloudflareConnection.entry],
              let account = availableAccounts.first(where:{ $0.fieldID == connector.text("connection") }) else { return [] }
        let allowed = CloudflareBinding.permitted(definition,binding:connector,account:account,official:package.isOfficial)
        let visible = definition.items("operations").filter { $0.strings("availability").contains(page.text("kind")) }
        return allowed.intersection(connector.strings("operations")).intersection(visible.map(\.fieldID))
    }
}
