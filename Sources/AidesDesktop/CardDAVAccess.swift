import AidesCore
import Foundation

/// The account, the selected book and the enabled connector operations are
/// independent limits. A field read also gates using that field in a write.
struct CardDAVAccess: Equatable {
    let book: String
    let allowed: Set<String>
    static let closed = Self(book: "", allowed: [])

    private init(book: String, allowed: Set<String>) {
        self.book = book
        self.allowed = allowed
    }

    @MainActor
    static func resolve(_ client: ComponentClient, binding: ComponentJSON) -> Self? {
        guard binding.text("kind") == "view", binding.text("entry") == "carddav" else { return nil }
        guard client.areaEnabled, binding.flag("enabled"), client.bindings.contains(binding),
              !client.pagePresentation(binding).needsReview,
              client.catalog?.strings("unavailablePages").contains(binding.fieldID) == false,
              let link = client.bindings.first(where: { $0["id"] == binding["connector"] }),
              [binding, link].allSatisfy({ item in
                  guard let expiry = item["expires"] else { return true }
                  return Double(expiry.intValue ?? 0) > Date.now.timeIntervalSince1970
              }),
              CardDAVPage.applies(binding, connector: link), link.flag("enabled"),
              link["version"] == binding["connectorVersion"], link["installation"] == binding["installation"],
              link.items("resources").count == 1, let book = link.strings("resources").first,
              NextcloudChoice.valid(book, entry: "carddav"),
              binding["configuration"]?.text("resource").utf8.elementsEqual(book.utf8) == true,
              link["dataPurposes"] == nil || link.strings("dataPurposes").contains("display"),
              let account = client.availableAccounts.first(where: { $0["id"] == link["connection"] }),
              client.catalog?["accountAccess"]?[account.fieldID]?.text("status") == "active",
              account.text("origin") == "https://carddav.invalid", account.text("method") == "appPassword",
              let package = client.installations.first(where: { $0["id"] == binding["installation"] }),
              package["manifest"]?.fieldID == "contacts", package.canJoinArea, client.isMember(package),
              let connector = package["connectors"]?["carddav"], let uses = connector["purposeUses"],
              let service = ServiceResourceSelection(connector: connector, entry: "carddav", installation: package.fieldID),
              service.accepts(account) else { return .closed }
        if let rules = link["resourcePurposes"] {
            guard let key = rules.objectValue?.keys.first(where: { $0.utf8.elementsEqual(book.utf8) }),
                  rules.strings(key).contains("display") else { return .closed }
        }
        let scopes = Set(account.strings("scopes"))
        guard scopes.contains("card.read") else { return .closed }
        let required = ["phones":"card.phone", "emails":"card.email", "update":"card.update", "create":"card.create"]
        var enabled = Set<String>()
        for name in ["search","phones","emails","duplicates","create","update"] {
            let action = ["create","update"].contains(name) ? name : "read"
            guard required[name].map(scopes.contains) != false,
                  action == "read" || !NextcloudChoice.systemBook(book),
                  link.strings("operations").contains(name), account.strings("serviceOperations").contains(name),
                  uses.strings(name).contains("display"), let op = service.operations.first(where: { $0.fieldID == name }),
                  op.text("connection") == "carddav", op.strings("resources") == ["book"],
                  op.strings("availability") == ["view"], Set(op.strings("effects")) == [action,"outbound"],
                  let route = op["execution"], route.text("adapter") == "host", route["version"]?.intValue == 1,
                  route.text("capability") == "service",
                  route["profile"]?.fieldID == "carddav", route.text("action") == action else { continue }
            enabled.insert(name)
        }
        return Self(book: book, allowed: enabled)
    }

    var sources: Set<String> { allowed.intersection(["search"]) }
    var canCreate: Bool { allowed.isSuperset(of: ["duplicates","create"]) }
    var fields: [String] { ["phone","email"].filter { allowed.contains($0 + "s") } }
    var canBrowse: Bool { allowed.contains("search") }
    var canEdit: Bool { canBrowse && allowed.contains("update") }

    /// Only the permitted field is preselected after a row reset. Never
    /// reinterpret a phone draft or its prior-value check as an email.
    func editing(_ proposed: ComponentJSON, previous: ComponentJSON) -> ComponentJSON {
        var next = proposed
        for key in ["phone","email"] where !fields.contains(key) {
            next = next.updating(key, .string(""))
        }
        if !fields.contains(next.text("mode")) {
            next = next.updating("mode", .string(fields.first ?? ""))
        }
        if fields.isEmpty || previous["mode"] != next["mode"] {
            next = next.updating("index", nil).updating("previous", .string("")).updating("value", .string(""))
        }
        return next
    }

    func shows(_ node: ComponentJSON, row: ComponentJSON, result: ComponentJSON?) -> Bool {
        switch node.text("type") {
        case "sheet": return canCreate
        case "table": return canBrowse
        case "form" where row == .null: return canBrowse
        case "group" where node.text("visibleWhen") == "writable": return canEdit && row.flag("writable")
        case "input" where ["email","phone"].contains(node.fieldID):
            return canCreate && fields.contains(node.fieldID)
        case "toggle" where node.fieldID == "editValue": return !fields.isEmpty
        case "form" where node.text("visibleWhen") == "editValue": return !fields.isEmpty
        case "text" where node.text("text") == "@l10n:carddav.editing": return !fields.isEmpty
        case "button", "result":
            switch node.text("action") {
            case "phones","emails": return canBrowse && allowed.contains(node.text("action"))
            case "duplicates": return canCreate
            case "create","separate":
                return canCreate && result?["hasDuplicates"] == .bool(node.text("action") == "separate")
            case "change": return canEdit && row.flag("writable") && !fields.isEmpty
            case "rename","reorganize": return canEdit && row.flag("writable")
            default: return false
            }
        default: return true
        }
    }

    /// Render-time filtering is not an invocation grant. Rebuild this access
    /// from the live catalog immediately before sending the resolved input.
    func permits(_ action: ComponentJSON, input: ComponentJSON, readOnly: Bool, row: ComponentJSON,
                 listing: ComponentJSON?, prior: ComponentJSON?) -> Bool {
        let name = action.text("operation")
        guard allowed.contains(name), input.text("resource").utf8.elementsEqual(book.utf8) else { return false }
        if readOnly { return name == "search" && action.fieldID == name && row == .null }
        if name == "duplicates" || name == "create" {
            guard row == .null, canCreate,
                  fields.contains("phone") || input["phone"] == .string(""),
                  fields.contains("email") || input["email"] == .string("") else { return false }
            if name == "duplicates" { return action.fieldID == name }
            guard let separate = prior?["hasDuplicates"]?.boolValue, let token = prior?["review"]?.stringValue,
                  !token.isEmpty, input.text("review").utf8.elementsEqual(token.utf8) else { return false }
            return action.fieldID == (separate ? "separate" : "create") && input["separate"] == .bool(separate)
        }
        guard canBrowse, !row.fieldID.isEmpty, input.fieldID.utf8.elementsEqual(row.fieldID.utf8),
              listing?.items("items").contains(row) == true else { return false }
        if name == "phones" || name == "emails" { return action.fieldID == name }
        guard name == "update", canEdit, row.flag("writable"),
              input.text("selectedName").utf8.elementsEqual(row.text("name").utf8) else { return false }
        switch action.fieldID {
        case "rename": return input.text("field") == "name"
        case "reorganize": return input.text("field") == "organization"
        case "change": return fields.contains(input.text("field"))
        default: return false
        }
    }
}
