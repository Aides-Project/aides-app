import AidesCore
import Foundation

/// The connector picks one permanent shop. OAuth subject and endpoint stay
/// on the server, which rechecks both for every page of every request.
struct ShopNativeAccess: Equatable {
    static let inputs: [String:Set<String>] = [
        "products":["resource","page"], "variants":["resource","page","product"],
        "inventory":["resource","page"], "locations":["resource","page"],
        "levels":["resource","page","item"], "low":["resource","page","location","threshold"],
        "orders":["resource","page","days"]
    ]
    let shop: String
    let accountLabel, accountID: String
    let allowed: Set<String>

    static func validShop(_ value: String) -> Bool {
        value.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com/) != nil
    }

    static func granted(_ operation: ComponentJSON, connector: ComponentJSON, account: ComponentJSON,
                        binding: ComponentJSON, shop: String) -> Bool {
        binding.text("kind") == "view" && binding["configuration"]?.objectValue?.isEmpty != false &&
            allowsSource(operation,connector:connector,account:account,binding:binding,shop:shop)
    }

    static func allowsSource(_ operation: ComponentJSON, connector: ComponentJSON, account: ComponentJSON,
                             binding: ComponentJSON, shop: String) -> Bool {
        let name = operation.fieldID, kind = binding.text("kind")
        guard inputs[name] != nil, validShop(shop),
              kind == "view" || (kind == "widget" && name == "low"),
              binding.text("entry") == "shopify", binding.flag("enabled"),
              connector.text("kind") == "connector", connector.text("entry") == "shopify", connector.flag("enabled"),
              connector["id"] == binding["connector"], connector["installation"] == binding["installation"],
              connector["area"] == binding["area"], connector["version"] == binding["connectorVersion"],
              connector.strings("operations").contains(name), connector["resources"] == .array([.string(shop)]),
              connector["availableOperations"] == nil || connector.strings("availableOperations").contains(name),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              UUID(uuidString:account.fieldID) != nil, account["id"] == connector["connection"],
              account["installation"] == binding["installation"], account.text("entry") == "shopify",
              account.text("declaration") == "shopify", account.text("method") == "oauth",
              account.text("origin") == "https://shopify.invalid", account.strings("serviceOperations").contains(name),
              operation.text("connection") == "shopify", operation.strings("availability").contains(kind),
              operation.strings("resources") == ["shop"], let execution = operation["execution"],
              execution.text("adapter") == "host", execution["version"]?.intValue == 1,
              execution.text("capability") == "service", execution.text("action") == "read",
              execution["profile"]?.fieldID == "shopify" else { return false }
        if let rules = connector["resourcePurposes"], rules != .null, !rules.strings(shop).contains("display") {
            return false
        }
        return true
    }

    static func accepts(_ page: ComponentPage) -> Bool {
        func displayOnly(_ node: ComponentJSON) -> Bool {
            let type = node.text("type")
            return !NativePresentation.inputs.contains(type) && type != "button" &&
                (node["action"] == nil || type == "result") && node["createAction"] == nil &&
                node["documents"] != .bool(true) && node["reference"] == nil &&
                node.items("children").allSatisfy(displayOnly)
        }
        guard page.content["presentationVersion"] == .number(4), page.content["chat"] == nil,
              page.editor == nil, page.sources.isEmpty, page.controls.allSatisfy(displayOnly),
              let state = page.content["state"],
              state["resource"] == .string(""), state["location"] == .string(""),
              state["threshold"] == .string("5"), state["page"] == .string("1") else { return false }
        return page.content.items("actions").allSatisfy { action in
            guard let keys = inputs[action.fieldID] else { return false }
            return ProjectNativeAction.matches(action,keys:keys)
        }
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage) {
        guard Self.accepts(page),
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let resource = connector.strings("resources").first, Self.validShop(resource),
              let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
              client.catalog?["accountAccess"]?[account.fieldID] != nil, client.accountStatus(account.fieldID) == .active,
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              item["manifest"]?.fieldID == "shopify",
              let declared = item["connectors"]?["shopify"] else { return nil }
        shop = resource
        accountID = account.fieldID
        accountLabel = client.accountLabel(account) + " · " + accountID.prefix(8)
        allowed = Set(Self.inputs.compactMap { name, keys -> String? in
            guard let action = page.action(name), ProjectNativeAction.matches(action,keys:keys),
                  let result = page.resultNode(for:name), result.text("itemsKey") == "items",
                  declared["purposeUses"]?.strings(name).contains("display") == true,
                  let op = client.nativeHostOperation(action,page:binding),
                  Self.granted(op,connector:connector,account:account,binding:binding,shop:resource)
            else { return nil }
            return name
        })
        guard !allowed.isEmpty else { return nil }
    }
}
