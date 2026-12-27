import AidesCore
import Foundation

/// Only the native editor may supply a preview or a write. Every call still
/// goes through the page binding, OperationGateway and the service adapter.
struct BloggerAccess: Equatable {
    static let reads: Set<String> = ["blogs","posts","queue","detail"]
    static let writes: Set<String> = ["create","edit","publish","schedule"]
    static let keys: [String:Set<String>] = {
        let compare: Set<String> = ["resource","id","title","body","labels"]
        let edit = compare.union(["author","domain","version"])
        let publish = edit.union(["zone","audience"])
        return ["blogs":[],"posts":["resource","state","label","page"],"queue":["resource"],
                "detail":["resource","id"],"compare":compare,"create":edit.subtracting(["id"]),
                "edit":edit,"publish":publish,"schedule":publish.union(["when"])]
    }()

    let account: String
    // Retain identity in equality checks even when the account alias is unique.
    private let connectionID: String
    let blogs: Set<String>
    let allowed: Set<String>

    static func valid(_ id: String) -> Bool { id.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage, fields: ComponentJSON) {
        guard page.content["presentationVersion"]?.intValue == 4, page.editor == nil, page.sources.isEmpty,
              binding.text("entry") == "blogger", binding.text("kind") == "view", binding.flag("enabled"),
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              connector.text("kind") == "connector", connector.flag("enabled"), connector.text("entry") == "blogger",
              connector["area"] == binding["area"], connector["installation"] == binding["installation"],
              connector["version"] == binding["connectorVersion"],
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              let identity = client.connections.first(where: { $0["id"] == connector["connection"] }),
              identity["installation"] == binding["installation"], identity.text("method") == "oauth",
              identity.text("entry") == "blogger", identity.text("declaration") == "blogger",
              identity.text("origin") == "https://www.googleapis.com", client.accountStatus(identity.fieldID) == .active,
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              let declared = item["connectors"]?["blogger"] else { return nil }
        account = client.accountLabel(identity)
        connectionID = identity.fieldID
        let rules = connector["resourcePurposes"]
        let roots = Set(connector.strings("resources").filter { id in
            Self.valid(id) && (binding["configuration"]?["resource"].map { $0 == .string(id) } ?? true) &&
                (rules == nil || rules == .null || rules?.strings(id).contains("display") == true)
        })
        blogs = roots
        allowed = Set(Self.keys.compactMap { name, keys -> String? in
            let effect = Self.reads.contains(name) || name == "compare" ? "read" : name == "create" ? "create" : "update"
            guard name == "blogs" || roots.contains(fields.text("resource")),
                  connector.strings("operations").contains(name),
                  connector["availableOperations"] == nil || connector.strings("availableOperations").contains(name),
                  identity.strings("serviceOperations").contains(name),
                  declared["purposeUses"]?.strings(name).contains("display") == true,
                  let action = page.action(name), ProjectNativeAction.matches(action,keys:keys),
                  let result = page.resultNode(for:name), result["itemsKey"] == nil || result.text("itemsKey") == "items",
                  let operation = client.nativeHostOperation(action,page:binding),
                  operation.fieldID == name, operation.text("connection") == "blogger",
                  operation.strings("availability").contains("view"),
                  operation.strings("resources") == (name == "blogs" ? [] : ["blog"]),
                  let execution = operation["execution"], execution.text("adapter") == "host",
                  execution["version"]?.intValue == 1, execution.text("capability") == "service",
                  execution["profile"]?.fieldID == "blogger", execution.text("action") == effect else { return nil }
            return name
        })
    }
}
