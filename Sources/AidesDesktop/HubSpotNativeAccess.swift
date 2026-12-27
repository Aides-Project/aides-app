import AidesCore
import Foundation

/// One signed-in portal per connector. The host also verifies portal:user
/// against the OAuth subject and rechecks schema visibility on every read.
struct HubSpotNativeAccess: Equatable {
    static let inputs: [String:Set<String>] = [
        "pipelines":["resource"], "stages":["resource","pipeline"],
        "deals":["resource","pipeline","owner","stage","start","end","page"],
        "followup":["resource","pipeline","owner","stage","page"],
        "contacts":["resource","pipeline","deal","page"], "tasks":["resource","pipeline","deal","page"],
        "activities":["resource","pipeline","deal"], "due":["resource"]
    ]
    let portal: String
    let accountLabel, accountID: String
    let allowed: Set<String>

    static func record(_ value: String) -> Bool {
        value.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil
    }

    static func allowsSource(_ operation: ComponentJSON, connector: ComponentJSON, account: ComponentJSON,
                             binding: ComponentJSON, portal: String) -> Bool {
        let name = operation.fieldID, kind = binding.text("kind")
        guard inputs[name] != nil, record(portal),
              kind == "view" || (kind == "widget" && name == "due"),
              binding.text("entry") == "hubspot", binding.flag("enabled"),
              connector.text("kind") == "connector", connector.text("entry") == "hubspot", connector.flag("enabled"),
              connector["id"] == binding["connector"], connector["installation"] == binding["installation"],
              connector["area"] == binding["area"], connector["version"] == binding["connectorVersion"],
              connector.strings("operations").contains(name), connector["resources"] == .array([.string(portal)]),
              connector["availableOperations"] == nil || connector.strings("availableOperations").contains(name),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              UUID(uuidString:account.fieldID) != nil, account["id"] == connector["connection"],
              account["installation"] == binding["installation"], account.text("entry") == "hubspot",
              account.text("declaration") == "hubspot", account.text("method") == "oauth",
              account.text("origin") == "https://mcp.hubspot.com", account.strings("serviceOperations").contains(name),
              operation.text("connection") == "hubspot", operation.strings("availability").contains(kind),
              operation.strings("resources") == ["portal"], let execution = operation["execution"],
              execution.text("adapter") == "host", execution["version"]?.intValue == 1,
              execution.text("capability") == "service", execution.text("action") == "read",
              execution["profile"]?.fieldID == "hubspot" else { return false }
        if let rules = connector["resourcePurposes"], rules != .null, !rules.strings(portal).contains("display") {
            return false
        }
        return true
    }

    static func accepts(_ page: ComponentPage) -> Bool {
        guard page.content["presentationVersion"] == .number(4), page.content["chat"] == nil,
              page.editor == nil, page.sources.isEmpty, let state = page.content["state"]?.objectValue,
              Set(state.keys) == Set(inputs.values.flatMap { $0 }),
              state.allSatisfy({ $0.value == .string($0.key == "page" ? "1" : "") }),
              page.controls.allSatisfy({ ["text","binding","result"].contains($0.text("type")) &&
                  $0["children"] == nil && ($0["action"] == nil || $0.text("type") == "result") }),
              page.content.items("actions").count == inputs.count else { return false }
        return inputs.allSatisfy { name, keys in
            guard let action = page.action(name), page.resultNode(for:name)?.text("itemsKey") == "items" else { return false }
            return ProjectNativeAction.matches(action,keys:keys)
        }
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage) {
        guard Self.accepts(page), binding.text("kind") == "view", binding["configuration"]?.objectValue?.isEmpty != false,
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let resource = connector.strings("resources").first, Self.record(resource),
              let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
              client.catalog?["accountAccess"]?[account.fieldID] != nil, client.accountStatus(account.fieldID) == .active,
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              item["manifest"]?.fieldID == "hubspot",
              let declared = item["connectors"]?["hubspot"] else { return nil }
        portal = resource
        accountID = account.fieldID
        accountLabel = client.reportAccount(account)
        allowed = Set(Self.inputs.keys.compactMap { name -> String? in
            guard let action = page.action(name),
                  declared["purposeUses"]?.strings(name).contains("display") == true,
                  let op = client.nativeHostOperation(action,page:binding),
                  Self.allowsSource(op,connector:connector,account:account,binding:binding,portal:resource)
            else { return nil }
            return name
        })
        guard !allowed.isEmpty else { return nil }
    }
}
