import AidesCore
import Foundation

/// Trello's user token can see other boards. A host grant always names one
/// workspace AND board, even for a public board or a member of several teams.
struct TrelloScope: Sendable {
    static let origin = "https://api.trello.com"
    static let routes: [ServiceRoute] = {
        let selected: Set<String> = ["id","previous","version"]
        func route(_ name: String, _ fields: Set<String>, _ action: String = "read") -> ServiceRoute {
            ServiceRoute(profile:"trello",operation:name,action:action,origin:origin,endpoint:.official(origin),
                         methods:["token"],scopes:action == "read" ? ["read"] : ["read","write"],
                         callers:name == "cards" ? ["view","widget"] : ["view"],
                         inputs:fields.union(["resource"]),uses:[.display])
        }
        return [
            route("cards",["period","section","member","through","zone","page"]),
            route("sections",[]), route("members",[]), route("detail",["id"]), route("comments",["id"]),
            route("placement",["id","section","after"]),
            route("create",["projectVersion","section","sectionName","title"],"create"),
            route("comment",selected.union(["message"]),"create"),
            route("move",selected.union(["section","sectionName","after","afterName","before","beforeName",
                                         "positionVersion"]),"update"),
            route("assign",selected.union(["member","memberName"]),"update"),
            route("due",selected.union(["due"]),"update"), route("complete",selected,"update"),
            route("reopen",selected,"update"), route("archive",selected,"update")
        ]
    }()

    let operation: String
    let writing: Bool
    let widget: Bool
    let subject: String
    let binding: String
    let resource: String
    let workspace: String
    let board: String
    let input: CJ
    func text(_ key: String) -> String { input[key]?.stringValue ?? "" }

    static func id(_ value: String?) throws -> String {
        guard let value, value.wholeMatch(of:/[a-f0-9]{24}/) != nil else { throw ComponentAdapterError.invalid }
        return value
    }

    static func label(_ value: String?, max: Int = 512) throws -> String {
        guard let value, !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              value.utf8.count <= max, value.rangeOfCharacter(from:.controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        return value
    }

    func version(_ value: CJ) throws -> String {
        try TaskBasis.fingerprint([.string(binding),.string(subject),.string(resource),value] as [CJ])
    }

    init(_ operation: String, input: CJ, selector: String?, settings: CJ, caller: String,
         scopes: Set<String>, subject: String, binding: String) throws {
        guard let resource = selector, input["resource"] == .string(resource),
              settings["resources"]?.strings.contains(resource) == true,
              settings["resourcePurposes"] == nil ||
                settings["resourcePurposes"]?[resource]?.strings.contains("display") == true,
              let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), scopes.isSubset(of:["read","write"]), route.scopes.isSubset(of:scopes),
              let fields = input.objectValue, route.inputs.isSuperset(of:fields.keys),
              operation == "cards" || fields.count == route.inputs.count,
              fields.values.allSatisfy({ $0.stringValue != nil })
        else { throw ComponentAdapterError.denied }
        let parts = resource.components(separatedBy:".")
        guard parts.count == 3, parts.first == "trello" else { throw ComponentAdapterError.denied }
        self.resource = resource
        self.workspace = try Self.id(parts[1])
        self.board = try Self.id(parts[2])
        self.subject = try Self.id(subject)
        self.operation = operation
        self.input = input
        self.binding = binding
        widget = caller == "widget"
        writing = route.action != "read"
        for key in ["id","section","after","before","member"] where fields[key] != nil {
            let value = text(key)
            if operation == "cards" && value.isEmpty { continue }
            if key == "after" && value == "top" || key == "before" && value == "bottom" { continue }
            if operation == "assign" && key == "member" {
                if value != "none" {
                    let ids = try value.components(separatedBy:",").map { try Self.id($0) }
                    guard ids.count <= 20, Set(ids).count == ids.count else { throw ComponentAdapterError.invalid }
                }
            } else {
                _ = try Self.id(value)
            }
        }
        for key in ["version","projectVersion","positionVersion"] where fields[key] != nil {
            guard text(key).wholeMatch(of:/[a-f0-9]{64}/) != nil else { throw ComponentAdapterError.invalid }
        }
        if operation == "create" { _ = try Self.label(text("title")) }
        if operation == "comment" {
            let message = text("message")
            guard message.utf8.count <= 4096, !message.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                  message.rangeOfCharacter(from:CharacterSet.controlCharacters.subtracting(.newlines)) == nil
            else { throw ComponentAdapterError.invalid }
        }
    }
}
