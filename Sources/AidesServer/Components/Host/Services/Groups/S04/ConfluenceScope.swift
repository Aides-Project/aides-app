import AidesCore
import Foundation

/// Resource grants identify one site, space and page root. Site URLs and
/// same-name spaces are display data and never become request destinations.
struct ConfluenceScope: Sendable {
    static let origin = "https://api.atlassian.com"
    static let permissions = ["read":"read:page:confluence", "tree":"read:content.metadata:confluence",
        "space":"read:space:confluence", "search":"read:content-details:confluence", "write":"write:page:confluence"]
    static let routes: [ServiceRoute] = {
        func route(_ operation: String, _ fields: Set<String>, _ action: String = "read") -> ServiceRoute {
            var scopes: Set<String> = ["read","tree","space"]
            if ["tree","recent","search"].contains(operation) { scopes.insert("search") }
            if action != "read" { scopes.insert("write") }
            return ServiceRoute(profile:"confluence", operation:operation, action:action, origin:origin,
                endpoint:.official(origin), methods:["oauth"], scopes:scopes,
                callers:operation == "recent" ? ["view","widget"] : ["view"],
                inputs:fields.union(["resource"]), uses:[.display])
        }
        let change: Set<String> = ["id","version","visibility","review","title","body"]
        return [route("tree",["id","page"]), route("search",["query","page"]), route("recent",["page"]),
                route("detail",["id","version"]), route("diff",["id","version"]), route("draft",["id"]),
                route("review",["id","mode"]), route("save",change,"create"),
                route("publish",change,"update"), route("update",change,"update")]
    }()

    let resource, cloud, space, root, subject, binding, operation, id, mode: String
    let widget: Bool
    let input: CJ
    let page: Int
    let required: Set<String>
    var api: [String] { ["ex","confluence",cloud,"wiki"] }
    var v2: [String] { api + ["api","v2"] }
    func text(_ key: String) -> String { input[key]?.stringValue ?? "" }

    static func identifier(_ value: String?) throws -> String {
        guard let value, let n = Int64(value), n > 0, String(n) == value else { throw ComponentAdapterError.invalid }
        return value
    }

    static func safe(_ value: String, bytes: Int, multiline: Bool = false) -> Bool {
        (1...bytes).contains(value.utf8.count) && !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
        value.unicodeScalars.allSatisfy {
            (multiline && $0 == "\n") || (!CharacterSet.controlCharacters.contains($0) &&
                !CharacterSet.newlines.contains($0) && !(0x202A...0x202E).contains($0.value) &&
                !(0x2066...0x2069).contains($0.value))
        }
    }

    init(_ operation: String, input: CJ, selector: String?, settings: CJ, caller: String,
         scopes: Set<String>, subject: String, binding: String) throws {
        guard let resource = selector, input["resource"] == .string(resource),
              settings["resources"]?.strings.contains(resource) == true,
              settings["resourcePurposes"] == nil ||
                settings["resourcePurposes"]?[resource]?.strings.contains("display") == true,
              let route = Self.routes.first(where:{ $0.operation == operation }),
              route.callers.contains(caller), route.scopes.isSubset(of:scopes),
              scopes.isSubset(of:Self.permissions.keys), let fields = input.objectValue,
              route.inputs.isSuperset(of:fields.keys), fields.values.allSatisfy({ $0.stringValue != nil }),
              subject.wholeMatch(of:/[A-Za-z0-9:_-]{1,128}/) != nil, !binding.isEmpty
        else { throw ComponentAdapterError.denied }
        let parts = resource.components(separatedBy:".")
        guard parts.count == 4, parts[0] == "confluence",
              UUID(uuidString:parts[1])?.uuidString.lowercased() == parts[1] else { throw ComponentAdapterError.denied }
        self.resource = resource
        cloud = parts[1]
        space = try Self.identifier(parts[2])
        root = try Self.identifier(parts[3])
        self.operation = operation
        self.input = input
        self.subject = subject
        self.binding = binding
        widget = caller == "widget"
        required = Set(route.scopes.compactMap { Self.permissions[$0] })
        func value(_ key: String) -> String { input[key]?.stringValue ?? "" }
        let target = value("id")
        id = target.isEmpty && ["tree","search","recent"].contains(operation) ? root : try Self.identifier(target)
        let offset = value("page").isEmpty ? "1" : value("page")
        guard let index = Int(offset), (1...10).contains(index), String(index) == offset, caller != "widget" || index == 1
        else { throw ComponentAdapterError.invalid }
        page = index
        mode = operation == "review" ? value("mode") : operation
        if operation == "review" && !["save","publish","update"].contains(mode) { throw ComponentAdapterError.invalid }
        if operation == "search" {
            let query = value("query")
            guard Self.safe(query,bytes:160),
                  query.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == " " })
            else { throw ComponentAdapterError.invalid }
        }
        if operation == "diff" || route.action != "read" || !value("version").isEmpty {
            guard let n = Int(value("version")), (1...2_147_483_647).contains(n), String(n) == value("version")
            else { throw ComponentAdapterError.invalid }
        }
        if route.action != "read" {
            guard value("review").wholeMatch(of:/[a-f0-9]{64}/) != nil,
                  Self.safe(value("visibility"),bytes:256), Self.safe(value("title"),bytes:255),
                  Self.safe(value("body"),bytes:8192,multiline:true),
                  value("body").components(separatedBy:"\n").count <= 200 else { throw ComponentAdapterError.invalid }
        }
    }
}
