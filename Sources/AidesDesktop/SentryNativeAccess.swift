import AidesCore
import Foundation

/// The selector is an explicit grant, never a free-text field or a package
/// default. The host independently checks the private organization subject.
struct SentryNativeAccess: Equatable {
    static let fields: [String:Set<String>] = [
        "issues":["resource","days","version","page"],
        "detail":["resource","days","version","id"],
        "trend":["resource","days"]
    ]
    let resource, account, label: String
    let connector: ComponentJSON
    let allowed: Set<String>

    static func validResource(_ resource: String) -> Bool {
        let parts = resource.components(separatedBy:"/")
        guard resource.utf8.count <= 512, [3,5,9].contains(parts.count),
              parts.prefix(2).allSatisfy({ $0.wholeMatch(of:/[1-9][0-9]{0,19}/) != nil }),
              parts[2] != "None", parts[2].wholeMatch(of:/[A-Za-z0-9_-]{1,64}/) != nil else { return false }
        if parts.count >= 5 {
            guard parts[3].wholeMatch(of:/[A-Za-z0-9][A-Za-z0-9-]{0,38}/) != nil,
                  parts[4].wholeMatch(of:/[A-Za-z0-9_.-]{1,100}/) != nil,
                  ![".",".."].contains(parts[4]) else { return false }
        }
        return parts.count < 9 || (
            parts[5...6].allSatisfy { $0.wholeMatch(of:/[a-z0-9][a-z0-9_-]{0,99}/) != nil } &&
            parts[7].wholeMatch(of:/dpl_[a-zA-Z0-9]{1,96}/) != nil &&
            parts[8].wholeMatch(of:/[a-f0-9]{40}/) != nil)
    }

    static func accepts(_ page: ComponentPage) -> Bool {
        guard page.content["presentationVersion"] == .number(4), page.sources.isEmpty,
              page.editor == nil, page.content["chat"] == nil, page.content["refresh"] == nil,
              page.content["state"] == .object(["resource":.string(""),"days":.string("7"),
                  "version":.string(""),"page":.string("1"),"id":.string("")]),
              !page.content.items("actions").isEmpty else { return false }
        return page.content.items("actions").allSatisfy { action in
            guard let keys = fields[action.fieldID], ProjectNativeAction.matches(action,keys:keys),
                  let node = page.resultNode(for:action.fieldID), node.text("itemsKey") == "items" else { return false }
            let required = action.fieldID == "detail" ? ["link","github","vercel"] : action.fieldID == "issues" ? ["link"] : []
            return Set(required).isSubset(of:node.strings("fields"))
        }
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage? = nil) {
        let kind = binding.text("kind")
        guard page.map({ kind == "view" && Self.accepts($0) }) ?? true,
              ["view","widget"].contains(kind), binding.text("entry") == "sentry", binding.flag("enabled"),
              client.areaEnabled, client.area?.uuidString == binding.text("area"), client.bindings.contains(binding),
              !client.pagePresentation(binding).needsReview,
              let selected = binding["configuration"]?["resource"]?.stringValue, Self.validResource(selected),
              binding["configuration"] == .object(["resource":.string(selected)]),
              let grant = client.bindings.first(where:{ $0["id"] == binding["connector"] }),
              grant.flag("enabled"), grant.text("entry") == "sentry", grant.text("kind") == "connector",
              grant["area"] == binding["area"], grant["installation"] == binding["installation"],
              grant["version"] == binding["connectorVersion"], grant.strings("resources").contains(selected),
              grant["dataPurposes"] == nil || grant.strings("dataPurposes").contains("display"),
              let actor = client.connections.first(where:{ $0["id"] == grant["connection"] }),
              UUID(uuidString:actor.fieldID) != nil, client.catalog?["accountAccess"]?[actor.fieldID] != nil,
              client.accountStatus(actor.fieldID) == .active, actor["installation"] == binding["installation"],
              actor.text("entry") == "sentry", actor.text("declaration") == "sentry",
              actor.text("origin") == "https://sentry.io", actor.text("method") == "token",
              actor["scopes"] == .array([.string("event.read")]),
              let item = client.installations.first(where:{ $0["id"] == binding["installation"] }),
              !item.flag("invalid"), !item.flag("incompatible"), item["manifest"]?.fieldID == "sentry",
              let spec = item["connectors"]?["sentry"] else { return nil }
        if let rules = grant["resourcePurposes"], rules != .null, !rules.strings(selected).contains("display") { return nil }
        for expiry in [binding["expires"], grant["expires"], client.catalog?["accountAccess"]?[actor.fieldID]?["expiresAt"]] {
            guard let expiry else { continue }
            guard let end = expiry.intValue, Date(timeIntervalSince1970:Double(end)) > .now else { return nil }
        }
        resource = selected
        connector = grant
        account = actor.fieldID
        let name = client.accountLabel(actor)
        label = (name == actor.fieldID ? "Sentry" : name) + " · " + actor.fieldID.prefix(8)
        allowed = Set(Self.fields.keys.filter { name in
            guard kind == "view" || name == "trend",
                  grant.strings("operations").contains(name), actor.strings("serviceOperations").contains(name),
                  grant["availableOperations"] == nil || grant.strings("availableOperations").contains(name),
                  spec["purposeUses"]?.strings(name) == ["display"],
                  let op = spec.items("operations").first(where:{ $0.fieldID == name }),
                  op.strings("resources") == ["project"], op.text("connection") == "sentry",
                  op.strings("availability").contains(kind),
                  let execution = op["execution"], execution.text("adapter") == "host",
                  execution["version"] == .number(1), execution.text("capability") == "service",
                  execution.text("action") == "read", execution["profile"]?.fieldID == "sentry" else { return false }
            if let page {
                guard let action = page.action(name), client.nativeHostOperation(action,page:binding) == op else { return false }
            }
            return true
        })
        guard allowed.contains("issues") || allowed.contains("trend") else { return nil }
    }
}
