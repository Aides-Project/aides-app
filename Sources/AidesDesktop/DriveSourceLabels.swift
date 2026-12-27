import AidesCore
import Foundation

/// Offline pages have no account or operation grants. Resolve only their
/// declared connector from the files already loaded by LocalImport.
struct StoragePreviewConnector {
    let caller: String
    let id: String
    let definition: ComponentJSON

    init?(entry: String, files: [String:Data]) {
        guard entry.hasPrefix("views/") || entry.hasPrefix("widgets/"),
              let bytes = files["component.json"],
              let manifest = try? ComponentJSONDocument.decode(bytes,path:"component.json") else { return nil }
        caller = entry.hasPrefix("widgets/") ? "widget" : "view"
        let pages = manifest.items(caller + "s").filter { $0.text("entry") == entry }
        guard pages.count == 1, let page = pages.first else { return nil }
        let required = page.strings("requires").filter { $0.hasPrefix("connector:") }
        let dependencies = required.isEmpty ? page.strings("optionalRequires").filter { $0.hasPrefix("connector:") } : required
        guard dependencies.count == 1 else { return nil }
        let connectors = manifest.items("connectors").filter { "connector:" + $0.fieldID == dependencies[0] }
        guard connectors.count == 1, let connector = connectors.first,
              let path = connector["entry"]?.stringValue,
              let package = try? ComponentConnectorPaths(manifest: manifest, files: files),
              let body = package.definitions[path] else { return nil }
        id = connector.fieldID
        definition = body
    }
}

/// Fixed display values for declared data sources only. This is deliberately
/// separate from ComponentDriveActions, which controls live requests and grants.
struct DriveSourceLabels {
    private let profile: ComponentStorageProfile
    private let remote: String
    private let local: Bool

    init?(id: String, definition: ComponentJSON, caller: String) {
        guard let profile = ComponentStorageProfile.binding(entry:id,choices:definition.items("connections")),
              profile != .webdav, caller == "view" || (caller == "widget" && [.onedrive,.dropbox].contains(profile)) else { return nil }
        let operations = definition.items("operations")
        func host(_ id: String) -> ComponentJSON? {
            let matches = operations.filter { $0.fieldID == id }
            guard matches.count == 1, let op = matches.first, op.strings("availability").contains(caller),
                  op["execution"]?["adapter"] == .string("host"), op["execution"]?["version"] == .number(1)
            else { return nil }
            return op
        }
        let remote = caller == "widget" ? "recent" : "browse"
        guard let op = host(remote), op.text("connection") == id,
              profile != .googledrive || op.strings("availability") == ["view"],
              let execution = op["execution"], execution.text("capability") == "service",
              execution.text("action") == "read", execution["profile"]?.fieldID == id else { return nil }
        self.profile = profile
        self.remote = remote
        let list = host("list")
        local = caller == "view" && list?.strings("availability") == ["view"] && list?["connection"] == nil &&
            list?["execution"]?["profile"] == nil && list?["execution"]?["capability"] == .string("file") &&
            list?["execution"]?["action"] == .string("list")
    }

    func labels(for node: ComponentJSON, page: ComponentPage) -> [String:[String]] {
        guard page.localized, node.text("type") != "result",
              let source = page.sources.first(where:{ $0.fieldID == node.text("source") }),
              source.fieldID == source.text("operation") else { return [:] }
        let labels = ComponentMessages.driveLabels(profile.rawValue)
        if local && source.fieldID == "list" { return labels.filter { $0.key == "kind" } }
        guard source.fieldID == remote else { return [:] }
        return labels.filter { $0.key != "kind" }
    }
}

extension ComponentClient {
    /// A widget can display the current recent-items status, but must not
    /// acquire the view's browse, transfer or file-selection controls.
    func driveWidgetLabels(_ page: ComponentJSON) -> DriveSourceLabels? {
        guard page.text("kind") == "widget", page.flag("enabled"), bindings.contains(page),
              !pagePresentation(page).needsReview, let id = page["connector"]?.stringValue,
              let connector = bindings.first(where:{ $0.fieldID == id }),
              let profile = ComponentStorageProfile(rawValue:connector.text("entry")), [.onedrive,.dropbox].contains(profile),
              connector.strings("operations").contains("recent"), profile.acceptsResources(connector.strings("resources")),
              let connection = connector["connection"]?.stringValue, !connection.isEmpty,
              let account = connections.first(where:{
                  $0.fieldID == connection && $0["installation"] == connector["installation"]
              }), ComponentStorageProfile.account(account) == profile,
              account.strings("scopes").contains(profile.required),
              profile != .dropbox || (profile.allows(account.strings("scopes")) && account.strings("serviceOperations").contains("recent")),
              let package = installations.first(where:{ $0.fieldID == page.text("installation") }),
              let definition = package["connectors"]?[profile.rawValue] else { return nil }
        return DriveSourceLabels(id:profile.rawValue,definition:definition,caller:"widget")
    }
}
