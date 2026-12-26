import AidesCore
import Foundation

/// Task and project identifiers are opaque. In particular, never interpret a
/// project name or the default inbox as a missing selector.
struct TodoistScope: Sendable {
    let project: String
    let subject: String
    let generation: UUID
    let operation: String
    let input: CJ
    let widget: Bool
    let agent: Bool
    let destination: String?

    static func identifier(_ value: String) throws -> String {
        guard value.wholeMatch(of: #/[a-zA-Z0-9_-]{1,128}/#) != nil else { throw ComponentAdapterError.invalid }
        return value
    }

    init(operation: String, input: CJ, caller: String, selector: String?, settings: CJ,
         subject: String, generation: UUID, scopes: Set<String>) throws {
        guard let project = selector, let fields = input.objectValue,
              let route = Self.routes.first(where: { $0.operation == operation }),
              route.callers.contains(caller), route.inputs.isSuperset(of: fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil }),
              input["resource"] == .string(project),
              settings["resources"]?.strings.contains(project) == true,
              route.scopes.isSubset(of: scopes), scopes.isSubset(of: ["read","write","add"])
        else { throw ComponentAdapterError.denied }
        self.project = try Self.identifier(project)
        self.subject = try Self.identifier(subject)
        self.operation = operation
        self.input = input
        self.generation = generation
        widget = caller == "widget"
        agent = caller == "agent"
        if operation == "move" {
            guard let target = input["destination"]?.stringValue, target != project,
                  settings["resources"]?.strings.contains(target) == true,
                  settings["resourcePurposes"] == nil ||
                    settings["resourcePurposes"]?[target]?.strings.contains("display") == true
            else { throw ComponentAdapterError.denied }
            destination = try Self.identifier(target)
        } else {
            destination = nil
        }
    }

    static let origin = "https://api.todoist.com"
    static let routes: [ServiceRoute] = {
        let changes: Set<String> = ["title","notes","priority","labels","schedule","due","language"]
        let observed: Set<String> = ["id","version","previous"]
        func route(_ operation: String, _ inputs: Set<String>, _ action: String = "read",
                   agent: Bool = false) -> ServiceRoute {
            var scopes: Set<String> = ["read"]
            if action != "read" { scopes.insert(operation == "create" ? "add" : "write") }
            var callers: Set<String> = ["view"]
            if agent { callers.insert("agent") }
            if operation == "tasks" { callers.insert("widget") }
            return ServiceRoute(profile:"todoist", operation:operation, action:action, origin:origin,
                                endpoint:.official(origin + "/api/v1"), methods:["oauth"], scopes:scopes,
                                callers:callers, inputs:inputs.union(["resource"]),
                                uses:agent ? [.display,.localModel] : [.display])
        }
        return [
            route("tasks", ["period","search","label","section","page","task"], agent:true),
            route("sections", [], agent:true),
            route("detail", ["id"], agent:true),
            route("comments", ["id"]),
            route("create", changes.union(["section","parent","projectVersion"]), "create", agent:true),
            route("edit", changes.union(observed), "update", agent:true),
            route("close", observed, "update"),
            route("reopen", observed, "update"),
            route("move", observed.union(["destination","section"]), "update"),
            route("comment", observed.union(["message"]), "create")
        ]
    }()
}
