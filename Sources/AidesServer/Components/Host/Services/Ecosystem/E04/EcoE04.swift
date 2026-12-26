import AidesCore
import Foundation

enum EcoE04: ServiceAdapter {
    static let routes: [ServiceRoute] = {
        let selectors: Set<String> = ["tab","paragraph","start","end"]
        let changes = selectors.union(["mode","text","rows","columns"])
        func route(_ op: String, _ inputs: Set<String>, _ action: String = "read",
                   agent: Bool = false) -> ServiceRoute {
            let origin = agent ? "https://docsmcp.googleapis.com" : "https://docs.googleapis.com"
            return ServiceRoute(profile:agent ? "googledocsagent" : "googledocs",
                operation:op,action:action,origin:origin,endpoint:agent ? .specialized : .official(origin),
                methods:["oauth"],scopes:["file"],callers:agent ? ["agent"] : ["view"],inputs:inputs,
                requiresResource:op != "create",
                uses:agent ? [.display,.localModel] : (op == "export" ? [.display,.storage] : [.display]))
        }
        var result = [route("create",["title"],"create"),route("open",[]),route("export",["directory"],"create")]
        for agent in [false,true] {
            result.append(route("read",selectors.union(["heading","offset"]),agent:agent))
            result.append(route("preview",changes,agent:agent))
            result.append(route("commit",changes.union(["review"]),"update",agent:agent))
        }
        return result
    }()

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request, account = try session.principal(), route = session.route
        let agent = route.profile == "googledocsagent"
        guard account.entry == route.profile, account.declaration == route.profile, account.method == "oauth",
              account.scopes == ["file"], !account.expired, account.origin == route.origin,
              account.installation.uuidString == request.binding.component,
              request.binding.entry == route.profile, request.caller == (agent ? "agent" : "view"),
              request.localModel == (agent ? true : nil), let generation = request.binding.generation,
              let lease = request.accountLease,
              request.purposeGrant?.allowed.isSuperset(of:route.uses) == true,
              let values = request.input.objectValue, route.inputs == Set(values.keys)
        else { throw ComponentAdapterError.denied }

        let scope = try TaskBasis.fingerprint(CJ.array([.id(account.workspace),.id(account.id),.id(account.generation),
            .id(lease),.id(account.installation),.id(request.device),.id(request.binding.id),.id(generation),
            .id(request.binding.area),.int(request.binding.version),.string(route.profile)]))
        let api = DocsWorkflow(agent:agent,scope:scope) { call in
            try await exchange(call,session:session)
        }
        if route.operation == "create" {
            guard request.selector == nil, !agent else { throw ComponentAdapterError.denied }
            return try await api.create(request.input)
        }
        guard let id = request.selector, DocsWorkflow.valid(id),
              request.settings["resources"] == .array([.string(id)]) else { throw ComponentAdapterError.denied }
        if route.operation == "export" { return try await session.workspaceExport(id:id) }
        if !agent {
            _ = try await session.workspaceFile(id:id,editing:route.operation == "commit" || route.operation == "preview")
            if route.operation == "open" {
                return .object(["id":.string(id),"link":.string("https://docs.google.com/document/d/" + id + "/edit")])
            }
        }
        return try await api.run(route.operation,id:id,input:request.input)
    }

    private static func exchange(_ call: DocsWorkflow.Call, session: ServiceSession) async throws -> CJ {
        if case let .mcp(tool,args) = call {
            guard session.route.profile == "googledocsagent" else { throw ComponentAdapterError.denied }
            return try await session.workspaceMCP(tool:tool,arguments:args)
        }
        guard session.route.profile == "googledocs" else { throw ComponentAdapterError.denied }
        let response: ServiceResponse
        let mutation: Bool
        switch call {
        case .get(let id):
            mutation = false
            response = try await session.send(.get,path:["v1","documents",id],
                query:[.init(name:"includeTabsContent",value:"true"),
                       .init(name:"suggestionsViewMode",value:"DEFAULT_FOR_CURRENT_ACCESS"),
                       .init(name:"commentsViewMode",value:"COMMENTS_VIEW_MODE_OMITTED")])
        case .create(let title):
            mutation = true
            response = try await session.send(.post(.object(["title":.string(title)])),path:["v1","documents"])
        case let .update(id,body):
            mutation = true
            response = try await session.workspaceBatchUpdate(id:id,body:body)
        case .mcp: throw ComponentAdapterError.denied
        }
        if mutation && [400,401,403,404,409,412,429].contains(response.status) {
            session.rejectSpecializedMutation()
            if response.status == 400 && session.route.action == "update" { throw ComponentAdapterError.conflict }
        }
        try response.requireSuccess()
        guard [200,201].contains(response.status), OAuthStandardService.isJSON(response),
              let json = try? ComponentJSONDocument.decode(response.body,path:"docs"),
              json.objectValue != nil, json["error"] == nil else { throw ComponentAdapterError.invalid }
        return json
    }
}
