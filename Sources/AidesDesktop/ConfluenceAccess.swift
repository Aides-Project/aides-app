import AidesCore
import Foundation

/// This is a native enhancement for the reviewed Cloud route. Names alone
/// cannot turn an arbitrary component into a Confluence editor.
struct ConfluenceAccess: Equatable {
    static let writes: Set<String> = ["save","publish","update"]
    static let lists: Set<String> = ["tree","recent","search"]
    static let reads = lists.union(["detail","draft","diff"])
    static let keys: [String:Set<String>] = {
        var result: [String:Set<String>] = [
            "tree":["resource","id","page"], "recent":["resource","page"], "search":["resource","query","page"],
            "detail":["resource","id","version"], "diff":["resource","id","version"], "draft":["resource","id"],
            "review":["resource","id","mode"]
        ]
        for name in writes { result[name] = ["resource","id","version","visibility","review","title","body"] }
        return result
    }()

    let resource, label: String
    var accountID: String { account.fieldID }
    let allowed: Set<String>
    private let workspace, binding, connector, account, generation: ComponentJSON
    private let project: UUID?
    private let epoch: UUID

    static func numeric(_ value: String) -> Bool {
        guard let n = Int64(value) else { return false }
        return n > 0 && String(n) == value
    }

    static func root(_ resource: String) -> String? {
        let parts = resource.components(separatedBy:".")
        guard parts.count == 4, parts[0] == "confluence",
              UUID(uuidString:parts[1])?.uuidString.lowercased() == parts[1],
              numeric(parts[2]), numeric(parts[3]) else { return nil }
        return parts[3]
    }

    static func matches(_ action: ComponentJSON) -> Bool {
        let name = action.fieldID
        guard let keys = keys[name], name == action.text("operation"),
              let map = action["input"]?.objectValue, Set(map.keys) == keys else { return false }
        return map.allSatisfy { key, value in
            value == .string("$state." + (name == "tree" && key == "id" ? "parent" : key))
        }
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage, fields: ComponentJSON) {
        let source = "confluence", value = fields.text("resource")
        guard Self.root(value) != nil, page.editor == nil, page.sources.isEmpty,
              let workspace = client.catalog?["workspaceID"], workspace != .null,
              binding.text("kind") == "view", binding.flag("enabled"), binding.text("entry") == source,
              binding["configuration"]?["resource"].map({ $0 == .string(value) }) ?? true,
              let connector = client.bindings.first(where:{ $0["id"] == binding["connector"] }),
              connector.text("kind") == "connector", connector.flag("enabled"), connector.text("entry") == source,
              connector["area"] == binding["area"], connector["installation"] == binding["installation"],
              connector["version"] == binding["connectorVersion"], connector.strings("resources").contains(value),
              connector["dataPurposes"] == nil || connector.strings("dataPurposes").contains("display"),
              let account = client.connections.first(where:{ $0["id"] == connector["connection"] }),
              UUID(uuidString:account.fieldID) != nil, client.accountStatus(account.fieldID) == .active,
              account["installation"] == binding["installation"], account.text("entry") == source,
              account.text("declaration") == source, account.text("method") == "oauth",
              account.text("origin") == "https://api.atlassian.com",
              let item = client.installations.first(where:{ $0["id"] == binding["installation"] }),
              let generation = item["generation"], generation != .null, let declared = item["connectors"]?[source]
        else { return nil }
        if let rules = connector["resourcePurposes"], rules != .null, !rules.strings(value).contains("display") { return nil }
        self.workspace = workspace
        self.binding = binding
        self.connector = connector
        self.account = account
        self.generation = generation
        project = client.chatProject
        epoch = client.epoch
        label = client.accountLabel(account)
        resource = value
        allowed = Set(Self.keys.keys.filter { name in
            guard let action = page.action(name), Self.matches(action),
                  let result = page.resultNode(for:name), result.text("itemsKey") == "items",
                  connector.strings("operations").contains(name),
                  connector["availableOperations"] == nil || connector.strings("availableOperations").contains(name),
                  account.strings("serviceOperations").contains(name),
                  declared["purposeUses"]?.strings(name).contains("display") == true,
                  let op = client.nativeHostOperation(action,page:binding), op.fieldID == name,
                  op.text("connection") == source, op.strings("resources") == ["resource"],
                  op.strings("availability").contains("view"), let route = op["execution"],
                  route.text("adapter") == "host", route["version"]?.intValue == 1,
                  route.text("capability") == "service", route["profile"]?.fieldID == source else { return false }
            return route.text("action") == (name == "save" ? "create" : Self.writes.contains(name) ? "update" : "read")
        })
    }
}

extension ConfluenceAccess {
    static func edit(_ fields: ComponentJSON, previous: ComponentJSON) -> ComponentJSON {
        var next = fields
        if fields["resource"] != previous["resource"] {
            for key in ["parent","id","query","version"] { next = next.updating(key,.string("")) }
        }
        if fields["id"] != previous["id"] { next = next.updating("version",.string("")) }
        if ["resource","parent","query"].contains(where:{ fields[$0] != previous[$0] }) {
            next = next.updating("page",.string("1"))
        }
        return next
    }

    static func read(_ action: ComponentJSON, fields: ComponentJSON) -> ConfluenceRequest? {
        guard reads.contains(action.fieldID), matches(action),
              let input = try? ComponentPage.parameters(action,state:fields,row:.null) else { return nil }
        return ConfluenceRequest(operation:action.fieldID,input:input)
    }
}
