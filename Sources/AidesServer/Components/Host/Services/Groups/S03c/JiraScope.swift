import AidesCore
import Foundation

/// The same numeric project, issue and transition IDs can exist at multiple
/// sites. Bind display versions and form approvals to the exact resource too.
struct JiraScope: Sendable {
    static let origin = "https://api.atlassian.com"
    static let grants = ["read":"read:jira-work","write":"write:jira-work","users":"read:jira-user"]
    static let routes: [ServiceRoute] = {
        let issue: Set<String> = ["id","version","previous"]
        func route(_ name: String, _ keys: Set<String>, _ action: String = "read") -> ServiceRoute {
            var scopes: Set<String> = ["read"]
            if action != "read" { scopes.insert("write") }
            if name == "members" || name == "assign" { scopes.insert("users") }
            return ServiceRoute(profile:"jira",operation:name,action:action,origin:origin,
                endpoint:.official(origin),methods:["oauth"],scopes:scopes,
                callers:name == "issues" ? ["view","widget"] : ["view"],
                inputs:keys.union(["resource"]),uses:[.display])
        }
        return [
            route("issues",["member","period","page","through","zone"]),
            route("detail",["id"]), route("comments",["id"]), route("members",["id","query"]),
            route("types",[]), route("fields",["type"]), route("transitions",["id"]),
            route("form",["id","transition"]),
            route("create",["type","typeName","title","formVersion","values"],"create"),
            route("comment",issue.union(["message"]),"create"),
            route("assign",issue.union(["member","memberName"]),"update"),
            route("due",issue.union(["due"]),"update"),
            route("transition",issue.union(["transition","transitionName","from","to","formVersion","values"]),"update")
        ]
    }()

    let route: ServiceRoute
    let input: CJ
    let widget: Bool
    let subject: String
    let binding: String
    let resource: String
    let cloud: String
    let project: String
    var base: [String] { ["ex","jira",cloud,"rest","api","3"] }
    func text(_ key: String) -> String { input[key]?.text ?? "" }

    init(_ operation: String, input: CJ, selector: String?, settings: CJ, caller: String,
         scopes: Set<String>, subject: String, binding: String) throws {
        guard let selector, input["resource"] == .string(selector),
              settings["resources"]?.strings.contains(selector) == true,
              settings["resourcePurposes"] == nil ||
              settings["resourcePurposes"]?[selector]?.strings.contains("display") == true,
              let route = Self.routes.first(where:{ $0.operation == operation }),
              route.callers.contains(caller), route.scopes.isSubset(of:scopes),
              scopes.isSubset(of:Self.grants.keys),
              let fields = input.objectValue, route.inputs.isSuperset(of:fields.keys),
              operation == "issues" || route.inputs.subtracting(["values"]).isSubset(of:fields.keys),
              fields.values.allSatisfy({ $0.stringValue != nil && $0.text.utf8.count <= 16384 })
        else { throw ComponentAdapterError.denied }
        let parts = selector.components(separatedBy:".")
        guard parts.count == 3, parts[0] == "jira",
              UUID(uuidString:parts[1])?.uuidString.lowercased() == parts[1]
        else { throw ComponentAdapterError.denied }
        self.route = route
        self.input = input
        self.subject = try Self.user(subject)
        self.widget = caller == "widget"
        self.binding = binding
        self.resource = selector
        self.cloud = parts[1]
        self.project = try Self.id(parts[2])
        for key in ["id","transition","type"] where fields[key] != nil {
            _ = try Self.id(text(key))
        }
        if operation == "assign" || !text("member").isEmpty { _ = try Self.user(text("member")) }
        for key in ["version","formVersion"] where fields[key] != nil {
            guard text(key).wholeMatch(of:/[a-f0-9]{64}/) != nil else { throw ComponentAdapterError.invalid }
        }
    }

    static func id(_ raw: String?) throws -> String {
        guard let raw, raw.wholeMatch(of:/[1-9][0-9]{0,18}/) != nil, Int(raw) != nil
        else { throw ComponentAdapterError.invalid }
        return raw
    }

    static func user(_ raw: String?) throws -> String {
        guard let raw, raw.wholeMatch(of:/[A-Za-z0-9_-][A-Za-z0-9_:-]{0,127}/) != nil
        else { throw ComponentAdapterError.invalid }
        return raw
    }

    func version(_ values: [CJ]) throws -> String {
        try TaskBasis.fingerprint([.string(binding),.string(subject),.string(resource)] + values)
    }
}

struct JiraSite: Sendable {
    let url: String
    let name: String
    let key: String

    static func authorize(_ scope: JiraScope, resources: CJ) throws -> String {
        let matching = resources.list.filter { row in
            row["id"] == .string(scope.cloud) && row["scopes"]?.strings.contains("read:jira-work") == true
        }
        guard matching.count == 1, let site = matching.first,
              let url = site["url"]?.stringValue,
              url.wholeMatch(of:#/https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atlassian\.net/#) != nil,
              let scopes = site["scopes"]?.strings,
              scope.route.scopes.allSatisfy({ scopes.contains(JiraScope.grants[$0] ?? "") }),
              !url.isEmpty else { throw ComponentAdapterError.denied }
        return url
    }

    init(scope: JiraScope, resources: CJ, project: CJ) throws {
        let url = try Self.authorize(scope,resources:resources)
        guard project["id"] == .string(scope.project), project["archived"] != .bool(true),
              project["deleted"] != .bool(true),
              let key = project["key"]?.stringValue, key.wholeMatch(of:/[A-Z][A-Z0-9_]{0,63}/) != nil,
              let name = project["name"]?.stringValue, (1...512).contains(name.utf8.count)
        else { throw ComponentAdapterError.denied }
        self.url = url
        self.key = key
        self.name = name
    }
}
