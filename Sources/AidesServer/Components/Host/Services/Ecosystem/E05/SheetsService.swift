import AidesCore
import Foundation

enum EcoE05: ServiceAdapter {
    static let origin = "https://sheets.googleapis.com"
    static let agentOrigin = "https://sheetsmcp.googleapis.com"
    static let routes: [ServiceRoute] = [false,true].flatMap { agent -> [ServiceRoute] in
        func route(_ op: String, _ input: Set<String>, _ action: String = "read") -> ServiceRoute {
            .init(profile:agent ? "googlesheetsagent" : "googlesheets", operation:op, action:action,
                  origin:agent ? agentOrigin : origin, endpoint:agent ? .specialized : .official(origin + "/v4/spreadsheets"),
                  methods:["oauth"],scopes:["file"],callers:[agent ? "agent" : "view"],inputs:input,
                  requiresResource:op != "create", uses:agent ? [.display,.localModel] :
                      (op == "export" ? [.display,.storage] : [.display]))
        }
        let area: Set<String> = ["sheet","sheetId","range"]
        let draft = area.union(["mode","draft"])
        var result = [route("catalog",[]),route("read",area),route("preview",draft),
                      route("commit",draft.union(["version"]),"update"),
                      route("formula",draft.union(["version"]),"update")]
        if !agent {
            result += [route("open",[]),route("create",["title"],"create"),route("export",["directory"],"create")]
        }
        return result
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let r = session.request, route = session.route, account = try session.principal()
        let agent = route.profile == "googlesheetsagent"
        guard r.binding.entry == route.profile, r.profile == route.profile, account.entry == route.profile,
              account.declaration == route.profile, account.scopes == ["file"], account.origin == route.origin,
              account.method == "oauth", !account.expired, account.endpoint == nil, !account.privateNetwork,
              r.operation["connection"] == .string(route.profile), r.operation["id"] == .string(route.operation),
              r.caller == (agent ? "agent" : "view"), r.localModel == (agent ? true : nil),
              r.purposeGrant?.allowed.isSuperset(of:route.uses) == true,
              r.settings["connection"]?.uuid == account.id, r.conditional == nil,
              account.installation.uuidString == r.binding.component, let lease = r.accountLease,
              let fields = r.input.objectValue, Set(fields.keys) == route.inputs else { throw ComponentAdapterError.denied }
        if route.operation == "create" {
            guard !agent, r.selector == nil else { throw ComponentAdapterError.denied }
            try await WorkspaceOffice.approved(r)
            return try await SheetsAPI.create(title:r.input.field("title")) { command in
                try await command.rest(session)
            }
        }
        guard let generation = r.binding.generation, let file = r.selector, GoogleOfficeFile.valid(file),
              r.settings["resources"] == .array([.string(file)]) else { throw ComponentAdapterError.denied }
        if route.operation == "export" { return try await session.workspaceExport(id:file) }
        let scope = CJ.array([.string(route.profile),.id(account.id),.id(account.generation),
                              .id(account.workspace),.id(account.installation),.id(lease),.id(r.device),.id(r.binding.area),
                              .id(r.binding.id),.id(generation),.int(r.binding.version)])
        let api = SheetsAPI(file:file,authority:scope,input:r.input,operation:route.operation,metadata:{ editing in
            if agent { return .null } // No REST authority. The MCP service enforces editor rights at write.
            return .string(try await session.workspaceFile(id:file,editing:editing))
        }, exchange:{ command in
            if agent { return try await command.mcp(session) }
            return try await command.rest(session)
        })
        if route.action == "update" { return try await SheetsWriter.shared.write(api) }
        return try await api.run()
    }
}

/// Serialize overlapping submissions across both projects in this workspace
/// process. Remote collaborators can still race between comparison and write.
private actor SheetsWriter {
    static let shared = SheetsWriter()
    private var writing = Set<String>()

    func write(_ api: SheetsAPI) async throws -> CJ {
        guard writing.insert(api.file).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(api.file) }
        return try await api.run()
    }
}

enum SheetsCommand: Sendable {
    case create(String)
    case get(String, String?)
    case update(String, CJ)

    var mask: [String] {
        if case .get(_, .some) = self { return SheetsGrid.readMask }
        return SheetsGrid.catalogMask
    }

    var query: [URLQueryItem] {
        var result = [URLQueryItem(name:"fields",value:mask.joined(separator:","))]
        if case .get(_, let range?) = self { result.append(.init(name:"ranges",value:range)) }
        return result
    }

    func rest(_ session: ServiceSession) async throws -> CJ {
        let response: ServiceResponse
        switch self {
        case .create(let title):
            let body = CJ.object(["properties":.object(["title":.string(title)])])
            response = try await session.send(.post(body),path:[],query:query)
        case .get(let file,_):
            response = try await session.send(.get,path:[file],query:query)
        case .update(let file,let body):
            response = try await session.workspaceBatchUpdate(id:file,body:body)
        }
        if [400,401,403,404,409,412,429].contains(response.status) {
            session.rejectSpecializedMutation()
            if response.status == 400, case .update = self { throw ComponentAdapterError.conflict }
        }
        return try Self.decode(response)
    }

    static func decode(_ response: ServiceResponse) throws -> CJ {
        try response.requireSuccess()
        guard response.status == 200, OAuthStandardService.isJSON(response) else { throw ComponentAdapterError.invalid }
        let root = try ComponentJSONDocument.decode(response.body,path:"sheets",maxDepth:24)
        guard root.objectValue != nil, root["error"] == nil else { throw ComponentAdapterError.failed }
        return root
    }

    func agentRequest() throws -> (String,[String:CJ]) {
        switch self {
        case .create: throw ComponentAdapterError.denied
        case .get(let file,let range):
            var fields: [String:CJ] = ["spreadsheetId":.string(file),"fields":.array(mask.map(CJ.string))]
            if let range { fields["ranges"] = .array([.string(range)]) }
            return ("get_spreadsheet",fields)
        case .update(let file,let body):
            guard let requests = body["requests"] else { throw ComponentAdapterError.invalid }
            return ("update_spreadsheet",["spreadsheetId":.string(file),"requests":requests])
        }
    }

    func mcp(_ session: ServiceSession) async throws -> CJ {
        let (tool,args) = try agentRequest()
        let value = try await session.workspaceMCP(tool:tool,arguments:args)
        guard let content = value["content"], content.objectValue != nil, content["error"] == nil else {
            throw ComponentAdapterError.invalid
        }
        return content
    }
}
