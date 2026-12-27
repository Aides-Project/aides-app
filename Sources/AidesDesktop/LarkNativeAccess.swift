import AidesCore
import Foundation

/// A presentation can declare these actions, but only a live regional
/// connection can authorize them. Never grant one product via the other.
struct LarkNativeAccess: Equatable {
    static let origins = ["feishu":"https://open.feishu.cn","lark":"https://open.larksuite.com"]
    static let inputs: [String:Set<String>] = [
        "search":["resource","query","page"],
        "blocks":["resource","file","page","block"],
        "append":["resource","file","document","revision","version","text"],
        "tables":["resource","file","page"],
        "views":["resource","file","table","page"],
        "fields":["resource","file","table","view","page"],
        "records":["resource","file","table","view","field","query","page"],
        "create":["resource","file","table","view","field","fieldName","schema","value"],
        "update":["resource","file","table","view","field","fieldName","schema","value","record","version","before"]
    ]
    static let writes: Set<String> = ["append","create","update"]
    let source: String
    let resource: String
    let accountLabel, accountID: String
    let allowed: Set<String>

    static func accepts(_ resource: String, source: String) -> Bool {
        let parts = resource.components(separatedBy: ".")
        return origins[source] != nil && parts.count == 3 && parts.first == source &&
            parts.dropFirst().allSatisfy { $0.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil }
    }

    static func granted(_ operation: ComponentJSON, connector: ComponentJSON, account: ComponentJSON,
                        binding: ComponentJSON, resource: String) -> Bool {
        let source = binding.text("entry"), name = operation.fieldID
        guard let origin = origins[source], accepts(resource,source:source), inputs[name] != nil,
              binding.text("kind") == "view", binding.flag("enabled"),
              binding["configuration"]?["resource"].map({ $0 == .string(resource) }) ?? true,
              connector.text("kind") == "connector", connector.flag("enabled"), connector.text("entry") == source,
              connector["id"] == binding["connector"], connector["installation"] == binding["installation"],
              connector["area"] == binding["area"], connector["version"] == binding["connectorVersion"],
              connector.strings("operations").contains(name), connector.strings("resources").contains(resource),
              connector["availableOperations"] == nil || connector.strings("availableOperations").contains(name),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              UUID(uuidString:account.fieldID) != nil, account["id"] == connector["connection"],
              account["installation"] == binding["installation"], account.text("entry") == source,
              account.text("declaration") == source, account.text("method") == "oauth", account.text("origin") == origin,
              account.strings("serviceOperations").contains(name),
              operation.text("connection") == source, operation.strings("availability").contains("view"),
              operation.strings("resources") == ["folder"],
              let execution = operation["execution"], execution.text("adapter") == "host",
              execution["version"]?.intValue == 1, execution.text("capability") == "service",
              execution["profile"]?.fieldID == source else { return false }
        if let rules = connector["resourcePurposes"], rules != .null, !rules.strings(resource).contains("display") {
            return false
        }
        return execution.text("action") == (name == "create" ? "create" : writes.contains(name) ? "update" : "read")
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage, fields: ComponentJSON) {
        let profile = binding.text("entry"), folder = fields.text("resource")
        guard Self.accepts(folder, source:profile), page.editor == nil, page.sources.isEmpty,
              let connector = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let account = client.connections.first(where: { $0["id"] == connector["connection"] }),
              client.accountStatus(account.fieldID) == .active,
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              let declared = item["connectors"]?[profile] else { return nil }
        source = profile
        resource = folder
        accountLabel = client.accountLabel(account)
        accountID = account.fieldID
        allowed = Set(Self.inputs.compactMap { name, keys -> String? in
            guard let action = page.action(name), ProjectNativeAction.matches(action,keys:keys),
                  let result = page.resultNode(for:name),
                  result["itemsKey"] == nil || result.text("itemsKey") == "items",
                  declared["purposeUses"]?.strings(name).contains("display") == true,
                  let op = client.nativeHostOperation(action,page:binding),
                  Self.granted(op,connector:connector,account:account,binding:binding,resource:folder)
            else { return nil }
            return name
        })
    }
}
