import AidesCore
import Foundation

enum EcoN18: ServiceAdapter {
    private static func route(_ name: String, _ inputs: Set<String>, _ scope: String? = nil,
                              action: String = "read", callers: Set<String> = ["view"]) -> ServiceRoute {
        ServiceRoute(profile:"paperless",operation:name,action:action,origin:"https://paperless.invalid",
                     endpoint:.bound,methods:["token"],scopes:Set(["documents.read"] + (scope.map { [$0] } ?? [])),
                     callers:callers,inputs:inputs.union(["resource"]),
                     uses:callers.contains("agent") ? [.display,.localModel] : [.display])
    }

    static let routes = [
        route("search",["search","title","from","to","correspondent","tag","page"],callers:["view","agent"]),
        route("count",[],callers:["view","widget"]),
        route("versions",["id","version"]),
        route("preview",["id","version","revision","original","page"],"documents.preview"),
        route("compare",["id","version","newTitle","newTags"],"documents.edit"),
        route("update",["id","version","newTitle","newTags","review"],"documents.edit",action:"update"),
        route("upload",["handle","name","digest"],"documents.upload",action:"create"),
        route("task",["reference"],"documents.upload")
    ]

    static func client(_ session: ServiceSession) throws -> PaperlessAPI {
        let account = try session.principal(), r = session.request
        guard let route = routes.first(where:{ $0.operation == session.route.operation }),
              r.operation["id"] == .string(route.operation), r.action == route.action, route.callers.contains(r.caller),
              route.scopes.isSubset(of:account.scopes), r.profile == "paperless", r.binding.entry == "paperless",
              account.entry == r.binding.entry, r.operation["connection"] == .string("paperless"),
              let generation = r.binding.generation, let value = r.selector, let lease = r.accountLease,
              r.caller != "agent" || r.localModel == true,
              r.caller != "view" || r.mailBasis == nil,
              r.settings["resources"] == .array([.string(value)]),
              r.input["resource"] == .string(value) || r.input["resource"] == nil && ["count","search"].contains(route.operation),
              try session.endpoint().url() == ServiceEndpoint.selfHosted(account).url()
        else { throw ComponentAdapterError.denied }
        let scope = try TaskBasis.fingerprint([account.id.uuidString,account.subject,account.generation.uuidString,
            account.workspace.uuidString,account.installation.uuidString,r.binding.area.uuidString,
            r.binding.id.uuidString,generation.uuidString,String(r.binding.version),lease.uuidString,value])
        return try PaperlessAPI(tag:PaperlessAPI.decimal(value),scope:scope,input:r.input,endpoint:session.endpoint()) { command,path,query,headers,limit in
            try await session.send(command,path:path,query:query,headers:headers,limit:limit,trailingSlash:true)
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let api = try client(session), request = session.request
        switch session.route.operation {
        case "search": return try await api.search(count:false,agent:request.caller == "agent")
        case "count": return try await api.search(count:true,agent:false)
        case "versions": return try await api.listVersions()
        case "preview":
            let receipt = await request.store.snapshot().components.receipts[request.id]
            guard receipt?["status"] == .string("dispatching"), receipt?["binding"] == .id(request.binding.id),
                  receipt?["operation"] == .string("preview"), receipt?["device"] == .id(request.device),
                  request.operation["output"]?["properties"]?["preview"]?["type"] == .string("object")
            else { throw ComponentAdapterError.denied }
            return try await api.preview(check:{ try await session.check() })
        case "compare","update": return try await api.edit(commit:session.route.operation == "update")
        case "upload": return try await upload(session,api:api)
        case "task": return try await api.task()
        default: throw ComponentAdapterError.denied
        }
    }
}
