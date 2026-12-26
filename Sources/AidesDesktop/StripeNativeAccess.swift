import AidesCore
import Foundation

/// Only explicit, resource-bound reads. The server separately verifies the
/// restricted key's sandbox subject on every request (including each page).
struct StripeNativeAccess: Equatable {
    let account: String
    let allowed: Set<String>

    static let inputs: [String:[String:String]] = {
        let window = ["resource":"resource", "from":"from", "to":"to", "currency":"currency"]
        var inputs = ["overdue":window]
        for name in ["invoice", "payment", "subscription"] {
            inputs[name + "s"] = window.merging(["state":name + "State", "page":"page"]) { _, new in new }
        }
        inputs["allocations"] = ["resource":"resource", "id":"invoice", "page":"allocationPage"]
        inputs["charges"] = ["resource":"resource", "id":"payment", "page":"chargePage"]
        return inputs
    }()

    static func accepts(_ page: ComponentPage) -> Bool {
        guard page.content["presentationVersion"]?.intValue == 4, page.sources.isEmpty, page.editor == nil,
              page.content["refresh"] == nil,
              page.content["state"]?["resource"] == .string(""),
              page.content["configuration"]?["properties"]?["resource"]?.text("format") == "resource"
        else { return false }
        return page.content.items("actions").allSatisfy { action in
            guard let inputs = inputs[action.fieldID], action.text("operation") == action.fieldID,
                  action["input"] == .object(inputs.mapValues { .string("$state." + $0) }),
                  let node = page.resultNode(for:action.fieldID), node.text("itemsKey") == "items",
                  node["reference"] == nil else { return false }
            return true
        }
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage) {
        guard Self.accepts(page), binding.text("kind") == "view", binding.text("entry") == "stripe",
              let id = binding["configuration"]?["resource"]?.stringValue,
              id.wholeMatch(of:/acct_[A-Za-z0-9]{1,128}/) != nil,
              let source = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              source.text("kind") == "connector", source.flag("enabled"), source.text("entry") == "stripe",
              source["area"] == binding["area"], source["installation"] == binding["installation"],
              source["version"] == binding["connectorVersion"], source["resources"] == .array([.string(id)]),
              source["dataPurposes"] == nil || source.strings("dataPurposes").contains("display"),
              let actor = client.connections.first(where: { $0["id"] == source["connection"] }),
              UUID(uuidString:actor.fieldID) != nil, actor["installation"] == binding["installation"],
              actor.text("entry") == "stripe", actor.text("declaration") == "stripe",
              actor.text("origin") == "https://api.stripe.com", actor.text("method") == "token",
              client.catalog?["accountAccess"]?[actor.fieldID] != nil, client.accountStatus(actor.fieldID) == .active,
              let item = client.installations.first(where: { $0["id"] == binding["installation"] }),
              item["manifest"]?.fieldID == "stripe",
              let uses = item["connectors"]?["stripe"]?["purposeUses"] else { return nil }
        if let rules = source["resourcePurposes"], rules != .null, !rules.strings(id).contains("display") { return nil }
        account = id
        allowed = Set(Self.inputs.keys.filter { name in
            guard let action = page.action(name), let op = client.nativeHostOperation(action,page:binding),
                  source["availableOperations"] == nil || source.strings("availableOperations").contains(name),
                  actor.strings("serviceOperations").contains(name), uses.strings(name).contains("display"),
                  op.text("connection") == "stripe", op.strings("availability").contains("view"),
                  op.strings("resources") == ["account"], let execution = op["execution"],
                  execution.text("capability") == "service", execution.text("action") == "read",
                  execution["profile"]?.fieldID == "stripe" else { return false }
            return true
        })
        guard !allowed.isEmpty else { return nil }
    }
}

extension StripeNativeAccess {
    static func edit(_ proposed: ComponentJSON, previous: ComponentJSON) -> ComponentJSON {
        var fields = proposed.updating("resource",previous["resource"])
        if ["from","to","currency","invoiceState","paymentState","subscriptionState"].contains(where: {
            fields[$0] != previous[$0]
        }) { fields = fields.updating("page",.string("1")) }
        if fields["invoice"] != previous["invoice"] { fields = fields.updating("allocationPage",.string("1")) }
        if fields["payment"] != previous["payment"] { fields = fields.updating("chargePage",.string("1")) }
        return fields
    }
}
