import AidesCore
import Foundation

/// The existing page lease must also be current. Neither the package name nor
/// the presence of a form-shaped result establishes a Jira grant.
struct JiraFieldsAccess: Equatable {
    let epoch: UUID
    let binding, connector, account: ComponentJSON
    let resource: String
    let operations: Set<String>

    static let create: Set<String> = ["types","fields","create"]
    static let transition: Set<String> = ["transitions","form","transition"]

    static let inputs: [String:Set<String>] = [
        "issues": ["resource","period","through","zone","member","page"],
        "detail": ["resource","id"],
        "types": ["resource"],
        "transitions": ["resource","id"],
        "fields": ["resource","type"],
        "form": ["resource","id","transition"],
        "create": ["resource","type","typeName","title","formVersion","values"],
        "transition": ["resource","id","version","previous","transition","transitionName","from","to","formVersion","values"]
    ]

    static func accepts(_ action: ComponentJSON, result: ComponentJSON) -> Bool {
        guard let keys = inputs[action.fieldID], ProjectNativeAction.matches(action, keys: keys),
              result.text("action") == action.fieldID, result.text("type") == "result",
              result.text("itemsKey") == "items" else { return false }
        let required: Set<String> = switch action.fieldID {
        case "issues","detail": ["id","key","title","state","version","link"]
        case "types": ["id","title"]
        case "transitions": ["id","title","from","to"]
        case "fields","form": ["id","title","kind","required","choices"]
        default: ["id","key","title","state"]
        }
        return required.isSubset(of: result.strings("fields"))
    }

    @MainActor
    init?(_ client: ComponentClient, binding: ComponentJSON, page: ComponentPage, fields: ComponentJSON) {
        let resource = fields.text("resource")
        guard binding.text("entry") == "jira", page.editor == nil, page.sources.isEmpty,
              client.areaEnabled, client.area?.uuidString == binding.text("area"),
              let installation = client.installations.first(where: { $0["id"] == binding["installation"] }),
              client.isMember(installation),
              let view = installation["manifest"]?.items("views").first(where: { $0.fieldID == "jira" }),
              view.strings("requires") == ["connector:jira"],
              JiraFields.validResource(resource),
              let source = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              let account = client.connections.first(where: { $0["id"] == source["connection"] }),
              UUID(uuidString: account.fieldID) != nil, account.text("method") == "oauth",
              account.text("declaration") == "jira", account.text("origin") == "https://api.atlassian.com",
              account.strings("scopes").contains("read"), client.accountStatus(account.fieldID) == .active,
              [binding,source].allSatisfy({ row in
                  guard let expiry = row["expires"]?.intValue else { return true }
                  return Double(expiry) > Date.now.timeIntervalSince1970
              }) else { return nil }
        self.resource = resource
        self.epoch = client.epoch
        self.binding = binding
        self.connector = source
        self.account = account
        operations = Set(Self.inputs.keys.filter { name in
            guard let action = page.action(name), let result = page.resultNode(for: name),
                  Self.accepts(action, result: result),
                  client.projectGrant(action, binding: binding, resource: resource),
                  let op = client.nativeHostOperation(action, page: binding),
                  op.strings("resources") == ["project"] else { return false }
            return !["create","transition"].contains(name) || account.strings("scopes").contains("write")
        })
    }
}

extension JiraFields {
    /// A receipt without a verified readback cannot unlock a repeat submission.
    static func verified(_ result: ComponentJSON, action: String, submitted: ComponentJSON) -> Issue? {
        let resource = submitted.text("resource")
        guard result.flag("verified"), result.text("status") == "ok",
              let issue = issues(result, resource: resource, detail: true).first else { return nil }
        switch action {
        case "create":
            guard issue.title == submitted.text("title"),
                  result.items("items").first?["type"] == submitted["type"] else { return nil }
        case "transition":
            guard issue.id == submitted.text("id"), issue.state == submitted.text("to"),
                  issue.version != submitted.text("version") else { return nil }
        default: return nil
        }
        return issue
    }
}
