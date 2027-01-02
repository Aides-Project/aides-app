import AidesCore
import Foundation

/// A log binding has one source and no transfer, write or cloud grant.
/// Match host profiles, never the package ID or its editable labels.
enum ComponentLogAccess {
    static func declared(in definition: ComponentJSON?) -> Bool {
        definition?.items("operations").contains {
            $0["execution"]?["profile"]?.text("id").hasPrefix("logs.") == true
        } == true
    }

    static func actions(folder: Bool) -> Set<String> {
        folder ? ["list", "read"] : ["read"]
    }

    static func accepts(_ files: ComponentJSON?) -> Bool {
        guard files?.objectValue?.count == 1, let source = files?["source"] else { return false }
        let granted = Set(source.strings("actions"))
        return granted == actions(folder: false) || granted == actions(folder: true)
    }
}

struct ComponentLogSession: Equatable {
    let epoch: UUID
    let connector: ComponentJSON
    let source: String
    let action: String?
    var widget: Bool { action == nil }

    @MainActor
    init?(client: ComponentClient, binding: ComponentJSON, visible: Bool, localHost: Bool,
          pairedRead: Bool = false) {
        let kind = binding.text("kind")
        guard visible, localHost || pairedRead, client.areaEnabled, client.project == nil,
              ["view", "widget"].contains(kind), client.pages(kind).contains(binding),
              binding["widgetLayout"]?.flag("hidden") != true,
              let link = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              link["connection"] == nil, link.items("resources").count == 1,
              ComponentLogAccess.accepts(link["fileSelections"]),
              let package = client.installations.first(where: { $0["id"] == link["installation"] }),
              client.isMember(package), !package.flag("invalid"), !package.flag("incompatible"),
              let operations = package["connectors"]?[link.text("entry")]?.items("operations")
        else { return nil }
        func operation(_ profile: String, _ verb: String) -> String? {
            let matches = operations.filter { $0["execution"]?["profile"]?["id"] == .string(profile) }
            guard matches.count == 1, let op = matches.first, let execution = op["execution"],
                  execution.text("adapter") == "host", execution.text("capability") == "file",
                  execution["version"] == .number(1), execution.text("action") == verb,
                  op["effects"] == .array([.string("read")]), op["resources"] == .array([.string("logs")]),
                  op.strings("availability") == [kind], !op.fieldID.isEmpty,
                  operations.count(where: { $0.fieldID == op.fieldID }) == 1,
                  link.strings("operations").contains(op.fieldID) else { return nil }
            return op.fieldID
        }
        guard let list = operation(kind == "widget" ? "logs.summary" : "logs.list", "list") else { return nil }
        if kind == "view" {
            guard let read = operation("logs.page", "read") else { return nil }
            action = read
        } else {
            action = nil
        }
        epoch = client.displayEpoch(binding)
        connector = link
        source = list
    }

    func accepts(_ page: ComponentPage) -> Bool {
        let actions = page.content.items("actions")
        guard page.sources.count == 1, page.sources.first?.text("operation") == source else { return false }
        if let action { return actions.count == 1 && actions.first?.text("operation") == action }
        return actions.isEmpty
    }
}

extension ComponentClient {
    /// Reserve the renderer even when a grant is missing. A generic result
    /// renderer would otherwise expose opaque references and cursor fields.
    func usesLogs(_ binding: ComponentJSON) -> Bool {
        guard let link = bindings.first(where: { $0["id"] == binding["connector"] }),
              let item = installations.first(where: { $0["id"] == binding["installation"] })
        else { return false }
        return ComponentLogAccess.declared(in: item["connectors"]?[link.text("entry")])
    }
}
