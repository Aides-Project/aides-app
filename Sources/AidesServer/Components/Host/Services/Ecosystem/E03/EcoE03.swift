import AidesCore
import Foundation

enum EcoE03: ServiceAdapter {
    static let routes: [ServiceRoute] = {
        func route(_ op: String, _ keys: Set<String>, _ action: String = "read") -> ServiceRoute {
            ServiceRoute(profile:"onenote",operation:op,action:action,origin:OutlookOAuth.origin,
                         endpoint:.official(OneNoteWire.base),methods:["oauth"],
                         scopes:action == "read" && op != "preview" ? ["read"] : ["read","write"],
                         callers:["view"],inputs:keys.union(["resource"]),uses:[.display])
        }
        let section: Set<String> = ["section"]
        let page = section.union(["page"])
        let write = page.union(["version","title","text"])
        return [route("browse",["offset"]),route("pages",section.union(["search","offset"])),
                route("read",page.union(["offset"])),
                route("preview",write.union(["change","ordinal","previous"])),
                route("create",section.union(["version","title","text","review"]),"create"),
                route("append",write.union(["review"]),"update"),
                route("replace",write.union(["ordinal","previous","review"]),"update")]
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), request = session.request
        guard account.method == "oauth", account.entry == "onenote", account.declaration == "onenote",
              account.origin == OutlookOAuth.origin, !account.expired,
              request.caller == "view", request.binding.entry == "onenote",
              let selected = request.selector, request.settings["resources"] == .array([.string(selected)]),
              request.input["resource"] == .string(selected), account.scopes.isSubset(of:["read","write"]),
              account.scopes.isSuperset(of:session.route.scopes),
              request.input.objectValue?.values.allSatisfy({ $0.stringValue != nil }) == true
        else { throw ComponentAdapterError.denied }
        let identity = try TaskBasis.fingerprint([account.subject,account.generation.uuidString,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",String(request.binding.version),account.workspace.uuidString,account.installation.uuidString])
        let api = OneNoteAPI(root:selected,identity:identity,write:account.scopes.contains("write")) {
            command, path, query, html in
            let result = try await session.send(command,path:path,query:query,
                headers:html ? ["Accept":"text/html"] : [:],limit:1 << 20)
            if [400,401,403,404,405,413,415,422,429].contains(result.status), session.possibleMutation {
                switch command {
                case .oneNotePatch, .oneNoteCreate: session.rejectSpecializedMutation()
                default: break
                }
            }
            return result
        }
        return try await api.execute(session.route.operation,request.input)
    }
}
