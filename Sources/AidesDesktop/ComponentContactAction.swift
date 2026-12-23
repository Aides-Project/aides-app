import AidesCore
import Foundation

extension ComponentClient {
    func contactSource(for view: ComponentJSON) -> ComponentJSON? {
        guard view.text("kind") == "view", let id = view["connector"],
              let connector = bindings.first(where: { $0["id"] == id }),
              connector["apple"]?.text("profile") == "apple.contacts" else { return nil }
        return connector
    }
}

/// The action identifies both the precise operation and the native selection
/// semantics. Page defaults, layout and configuration cannot supply record IDs.
enum ComponentContactAction: String, CaseIterable {
    case search, get, duplicates, create, separate, rename, append, replace

    static let names = ["givenName", "familyName", "organization"]
    static let draft = names + ["email", "phone"]

    var operation: String {
        switch self {
        case .create, .separate: "create"
        case .rename, .append, .replace: "update"
        default: rawValue
        }
    }
    var writes: Bool { operation == "create" || operation == "update" }

    var inputs: [String: ComponentJSON] {
        let fields: [String]
        let update = ["id", "selectedName", "revision"]
        switch self {
        case .search: fields = ["query", "offset"]
        case .get: fields = ["id", "field", "offset"]
        case .duplicates: fields = Self.draft + ["offset"]
        case .create, .separate: fields = Self.draft + ["separate"]
        case .rename: fields = update + Self.names
        case .append: fields = update + ["field", "value"]
        case .replace: fields = update + ["field", "value", "entry", "previous"]
        }
        var values = Dictionary(uniqueKeysWithValues: fields.map { ($0, ComponentJSON.string("$state." + $0)) })
        if operation == "create" { values["review"] = .string("$result.review") }
        if self == .separate { values["separate"] = .bool(true) }
        if self == .rename { values["field"] = .string("name") }
        return values
    }

    @MainActor
    func enabled(in page: ComponentPage, binding: ComponentJSON, client: ComponentClient) -> Bool {
        guard let connector = client.contactSource(for: binding), let source = connector["apple"],
              let version = connector["version"]?.intValue, source["revision"]?.intValue == version,
              connector.strings("resources").contains("apple"), source.strings("actions").contains(operation),
              let action = page.action(rawValue), action.text("operation") == operation,
              action["input"] == .object(inputs),
              let op = client.nativeHostOperation(action, page: binding),
              let route = AppleRoute.resolve(op, caller: "view"), route.profile == "apple.contacts",
              let schema = op["input"]?["properties"]?.objectValue else { return false }
        return inputs.keys.allSatisfy { schema[$0] != nil }
    }
}
