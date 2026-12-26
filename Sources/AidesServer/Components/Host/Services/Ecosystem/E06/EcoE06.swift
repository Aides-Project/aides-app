import AidesCore
import Foundation

enum EcoE06: ServiceAdapter {
    static let origin = "https://slides.googleapis.com"
    static let routes: [ServiceRoute] = {
        let edit: Set<String> = ["kind","slide","shape","value","position"]
        func route(_ operation: String, _ inputs: Set<String>, _ action: String = "read",
                   agent: Bool = false) -> ServiceRoute {
            ServiceRoute(profile:agent ? "googleslidesagent" : "googleslides",operation:operation,action:action,
                origin:agent ? "https://slidesmcp.googleapis.com" : origin,
                endpoint:agent ? .specialized : .official(origin+"/v1/presentations"),
                methods:["oauth"],scopes:["file"],callers:agent ? ["agent"] : ["view"],inputs:inputs,
                requiresResource:operation != "create",
                uses:agent ? [.display,.localModel] : operation == "export" ? [.display,.storage] : [.display])
        }
        var result = [route("open",[]),route("create",["title"],"create"),route("export",["directory"],"create")]
        for agent in [false,true] {
            result += [route("outline",["batch"],agent:agent),route("page",["slide","batch"],agent:agent),
                       route("thumbnail",["slide"],agent:agent),route("preview",edit,agent:agent),
                       route("commit",edit.union(["review"]),"update",agent:agent)]
        }
        return result
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, route = session.route, account = try session.principal()
        let agent = route.profile == "googleslidesagent", op = route.operation
        guard request.operation["id"] == .string(op), request.profile == route.profile,
              request.caller == (agent ? "agent" : "view"), request.conditional == nil,
              request.localModel == (agent ? true : nil), request.action == route.action,
              account.method == "oauth", !account.expired, account.endpoint == nil,
              account.origin == route.origin, !account.privateNetwork,
              let fields = request.input.objectValue, Set(fields.keys) == route.inputs,
              request.operation["connection"] == .string(route.profile), request.binding.entry == route.profile,
              account.entry == route.profile, account.declaration == route.profile, account.scopes == ["file"],
              request.binding.component == account.installation.uuidString,
              request.settings["connection"]?.uuid == account.id, request.mailBasis == nil,
              request.purposeGrant?.allowed.isSuperset(of:route.uses) == true,
              let generation = request.binding.generation, let lease = request.accountLease
        else { throw ComponentAdapterError.denied }
        let id = request.selector ?? ""
        guard op == "create" ? request.selector == nil :
            GoogleOfficeFile.valid(id) && request.settings["resources"] == .array([.string(id)])
        else { throw ComponentAdapterError.denied }
        if op == "export" { return try await session.workspaceExport(id:id) }
        let scope = try TaskBasis.fingerprint([route.profile,account.workspace.uuidString,account.installation.uuidString,
            account.id.uuidString,account.subject,account.generation.uuidString,lease.uuidString,
            request.device.uuidString,request.binding.area.uuidString,request.binding.id.uuidString,
            generation.uuidString,String(request.binding.version)])
        let channel: SlidesAPI.Channel
        var fileVersion: String?
        if agent {
            channel = .agent { try await session.workspaceMCP(tool:$0,arguments:$1) }
        } else {
            if op == "create" {
                try await WorkspaceOffice.approved(request)
            } else {
                fileVersion = try await session.workspaceFile(id:id,editing:op == "preview" || op == "commit")
            }
            channel = .human({ command,path,query in
                try await session.send(command,path:path,query:query)
            }, { try await session.workspaceBatchUpdate(id:id,body:$0) })
        }
        let api = SlidesAPI(id:id,scope:scope,input:request.input,channel:channel)
        switch op {
        case "create": return try await api.create()
        case "outline","open","page": return try await api.read(op)
        case "preview","commit": return try await api.change(commit:op == "commit")
        case "thumbnail":
            if !agent {
                guard request.operation["output"]?["properties"]?["preview"]?["type"] == .string("object")
                else { throw ComponentAdapterError.denied }
                try await WorkspaceOffice.approved(request)
            }
            let result = try await api.thumbnail(fetch:{ ticket in
                guard !agent else { throw ComponentAdapterError.denied }
                return try await session.transport.ticket(ticket,hosts:SlidesThumbnail.hosts,limit:524288,
                    beforeWrite:{ try await session.check() })
            },check:{ try await session.check() })
            if let fileVersion {
                guard try await session.workspaceFile(id:id,editing:false) == fileVersion
                else { throw ComponentAdapterError.conflict }
            }
            return result
        default: throw ComponentAdapterError.denied
        }
    }
}
