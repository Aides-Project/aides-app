import AidesCore
import Foundation

/// Independent credentials, IDs and outputs for human REST and local-model MCP.
enum EcoE02a: ServiceAdapter {
    static let routes: [ServiceRoute] = {
        func route(_ name: String, _ action: String, _ fields: Set<String>, agent: Bool = false) -> ServiceRoute {
            let origin = agent ? "https://tasksmcp.googleapis.com" : "https://tasks.googleapis.com"
            return ServiceRoute(profile:agent ? "googletasksagent" : "googletasks", operation:name,
                action:action, origin:origin, endpoint:agent ? .specialized : .official(origin + "/tasks/v1"),
                methods:["oauth"], scopes:action == "read" ? ["read"] : ["read","write"],
                callers:agent ? ["agent"] : ["view"], inputs:name == "lists" ? fields : fields.union(["resource"]),
                requiresResource:name != "lists", uses:agent ? [.display,.localModel] : [.display])
        }
        let target: Set<String> = ["id","version","original"]
        var result = [
            route("lists","read",["offset"]),
            route("directory","read",[],agent:true),
            route("subtask","create",target.union(["title"])),
            route("schedule","update",target.union(["scheduled"])),
            route("setdeadline","update",target.union(["deadline"])),
            route("move","update",target.union(["parent","previous"])),
            route("delete","delete",target)
        ]
        for agent in [false,true] {
            result += [
                route("tasks","read",["filter","offset"],agent:agent),
                route("create","create",agent ? ["title","scheduled","deadline","zone"] : ["title","scheduled","deadline"],agent:agent),
                route("edit","update",target.union(["title"]),agent:agent),
                route("complete","update",target,agent:agent),
                route("reopen","update",target,agent:agent)
            ]
        }
        return result
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let account = try session.principal(), request = session.request, route = session.route
        let agent = route.profile == "googletasksagent"
        guard account.entry == route.profile, account.declaration == route.profile,
              request.binding.entry == route.profile, request.operation["connection"] == .string(route.profile),
              request.caller == (agent ? "agent" : "view") else { throw ComponentAdapterError.denied }
        let calendar = Calendar(identifier:.gregorian)
        let day = calendar.dateComponents([.year,.month,.day],from:Date())
        guard let year = day.year, let month = day.month, let number = day.day else { throw ComponentAdapterError.invalid }
        let api = try GoogleTaskAPI(selector:request.selector,input:request.input,agent:agent,
            today:String(format:"%04d-%02d-%02d",year,month,number),
            binding:[request.binding.id.uuidString,request.binding.generation?.uuidString ?? "",
                     account.id.uuidString,account.generation.uuidString].joined(separator:"/"),
            account:account.name,canWrite:account.scopes.contains("write")) { call in
            switch call {
            case .rest(let command,let path,let parameters,let headers):
                guard !agent else { throw ComponentAdapterError.denied }
                let query = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name:$0.key,value:$0.value) }
                let result = try await session.send(command,path:path,query:query,headers:headers)
                if [400,401,403,404,410,429].contains(result.status) {
                    switch command {
                    case .post,.patch,.delete: session.rejectSpecializedMutation()
                    default: break
                    }
                }
                return try GoogleTaskCall.response(result)
            case .mcp(let tool,let arguments):
                guard agent else { throw ComponentAdapterError.denied }
                return try await session.workspaceMCP(tool:tool,arguments:arguments)
            }
        }
        return try await api.run(route.operation)
    }
}

enum GoogleTaskCall: Sendable {
    case rest(ServiceCommand,[String],[String:String],[String:String])
    case mcp(String,[String:CJ])

    static func response(_ result: ServiceResponse) throws -> CJ {
        switch result.status {
        case 400: throw ComponentAdapterError.invalid
        case 404,410: throw ComponentAdapterError.conflict
        case 204: return .null
        default: try result.requireSuccess()
        }
        guard [200,201].contains(result.status),
              let value = try? ComponentJSONDocument.decode(result.body,path:"tasks"),
              value.objectValue != nil, value["error"] == nil else { throw ComponentAdapterError.invalid }
        return value
    }
}
