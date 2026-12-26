import AidesCore
import Foundation

/// One selected workspace and project. A project name, a task URL or an
/// account email never confers access to another resource.
struct AsanaScope: Sendable {
    static let origin = "https://app.asana.com"
    static let base = origin + "/api/1.0"
    static let reading: Set<String> = ["users.read","workspaces.read","projects.read","tasks.read"]
    static let allowed = reading.union(["tasks.write","stories.read","stories.write"])
    static let routes: [ServiceRoute] = {
        let observed: Set<String> = ["id","version","previous"]
        func route(_ name: String, _ fields: Set<String>, _ action: String = "read") -> ServiceRoute {
            var scopes = reading
            if name == "comment" || name == "comments" { scopes.insert("stories.read") }
            if action != "read" { scopes.insert(name == "comment" ? "stories.write" : "tasks.write") }
            return ServiceRoute(profile:"asana",operation:name,action:action,origin:origin,
                endpoint:.official(base),methods:["oauth"],scopes:scopes,
                callers:name == "tasks" ? ["view","widget"] : ["view"],
                inputs:fields.union(["resource"]),uses:[.display])
        }
        return [
            route("tasks",["period","member","through","section","zone","page"]),
            route("sections",[]), route("detail",["id"]), route("subtasks",["id"]), route("comments",["id"]),
            route("create",["projectVersion","title"],"create"),
            route("comment",observed.union(["message"]),"create"),
            route("assign",observed.union(["member","memberName"]),"update"),
            route("move",observed.union(["section","sectionName"]),"update"),
            route("due",observed.union(["due"]),"update"),
            route("complete",observed,"update"), route("reopen",observed,"update")
        ]
    }()

    let resource: String
    let workspace: String
    let project: String
    let subject: String
    let binding: String
    let operation: String
    let widget: Bool
    let input: CJ

    static func gid(_ raw: String?) throws -> String {
        guard let raw, raw.wholeMatch(of:/[1-9][0-9]{0,23}/) != nil else { throw ComponentAdapterError.invalid }
        return raw
    }

    init(_ operation: String, input: CJ, selector: String?, settings: CJ, caller: String,
         scopes: Set<String>, subject: String, binding: String) throws {
        guard let resource = selector, input["resource"] == .string(resource),
              settings["resources"]?.strings.contains(resource) == true,
              settings["resourcePurposes"] == nil ||
                settings["resourcePurposes"]?[resource]?.strings.contains("display") == true,
              let route = Self.routes.first(where: { $0.operation == operation }),
              let fields = input.objectValue, route.inputs.isSuperset(of:fields.keys),
              operation == "tasks" || fields.count == route.inputs.count,
              fields.values.allSatisfy({ $0.stringValue != nil }),
              route.callers.contains(caller), route.scopes.isSubset(of:scopes), scopes.isSubset(of:Self.allowed)
        else { throw ComponentAdapterError.denied }
        let parts = resource.components(separatedBy:".")
        guard parts.count == 3, parts[0] == "asana" else { throw ComponentAdapterError.denied }
        self.resource = resource
        workspace = try Self.gid(parts[1])
        project = try Self.gid(parts[2])
        self.subject = try Self.gid(subject)
        self.operation = operation
        self.binding = binding
        self.input = input
        widget = caller == "widget"
        for key in ["id","section","member"] {
            guard let value = input[key]?.stringValue else { continue }
            if operation == "tasks" && value.isEmpty { continue }
            if operation == "assign" && key == "member" && value == "none" { continue }
            _ = try Self.gid(value)
        }
        for key in ["projectVersion","version"] {
            if let value = input[key]?.stringValue, value.wholeMatch(of:/[a-f0-9]{64}/) == nil {
                throw ComponentAdapterError.invalid
            }
        }
    }

    func version(_ value: CJ) throws -> String {
        try TaskBasis.fingerprint([.string(binding),.string(subject),.string(resource),value] as [CJ])
    }
}
