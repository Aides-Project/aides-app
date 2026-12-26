import AidesCore
import Foundation

extension JiraAPI {
    private func permission(_ keys: [String], issue: String? = nil) async throws {
        var params = ["permissions":keys.joined(separator:",")]
        if let issue { params["issueId"] = issue }
        else { params["projectId"] = scope.project }
        let result = try await get(["mypermissions"],params)
        guard keys.allSatisfy({ result["permissions"]?[$0]?["havePermission"] == .bool(true) })
        else { throw ComponentAdapterError.denied }
    }

    private func create(_ site: JiraSite) async throws -> CJ {
        try await permission(["CREATE_ISSUES"])
        let title = try JiraValue.line(scope.input["title"],limit:1024)
        guard title.count <= 255 else { throw ComponentAdapterError.invalid }
        let form = try await createForm(site)
        var fields = try form.encode(scope.text("values"),approved:scope.text("formVersion"))
        fields["summary"] = .string(title)
        fields["project"] = .object(["id":.string(scope.project)])
        fields["issuetype"] = .object(["id":.string(scope.text("type"))])
        let result = try await send(.post(.object(["fields":.object(fields)])),scope.base + ["issue"],[])
        guard let id = try? JiraScope.id(result["id"]?.stringValue), let key = result["key"]
        else { throw ComponentAdapterError.unknown }
        let created = try await issue(id,site:site,created:true)
        guard created.row["key"] == key, created.row["title"] == .string(title),
              created.row["type"] == scope.input["type"] else { throw ComponentAdapterError.unknown }
        return output(site,[created.row],verified:true)
    }

    private func checkedIssue(_ site: JiraSite) async throws -> JiraIssue {
        let item = try await issue(scope.text("id"),site:site)
        guard item.row["version"] == scope.input["version"], item.row["title"] == scope.input["previous"]
        else { throw ComponentAdapterError.conflict }
        return item
    }

    private func edit(_ item: JiraIssue, assigning: Bool) async throws -> CJ {
        let key = assigning ? "assignee" : "duedate"
        let required = assigning ? ["EDIT_ISSUES","ASSIGN_ISSUES"] : ["EDIT_ISSUES","SCHEDULE_ISSUES"]
        try await permission(required,issue:item.id)
        let metadata = try await get(["issue",item.id,"editmeta"])
        guard metadata["fields"]?[key]?["operations"]?.strings.contains("set") == true
        else { throw ComponentAdapterError.denied }
        if assigning {
            guard let current = item.row["member"], current != scope.input["member"],
                  let account = scope.input["member"], let name = scope.input["memberName"],
                  try await members(item.id,assigning:true).contains(.object(["id":account,"title":name]))
            else { throw ComponentAdapterError.denied }
            return .object(["accountId":account])
        }
        guard item.row["dueKind"] != .string("hidden") else { throw ComponentAdapterError.denied }
        if scope.text("due") == "clear" {
            guard metadata["fields"]?[key]?["required"] == .bool(false), item.row["dueKind"] == .string("day")
            else { throw ComponentAdapterError.denied }
            return .null
        }
        guard item.row["due"] != scope.input["due"] else { throw ComponentAdapterError.conflict }
        return .string(try JiraValue.date(scope.text("due")))
    }

    func write() async throws -> CJ {
        guard scope.route.action != "read", !scope.widget else { throw ComponentAdapterError.denied }
        let site = try await authorize()
        if scope.route.operation == "create" { return try await create(site) }
        let item = try await checkedIssue(site)
        let path = scope.base + ["issue",item.id]
        var comment: String?
        var target: String?
        switch scope.route.operation {
        case "transition":
            try await permission(["TRANSITION_ISSUES"],issue:item.id)
            let fresh = try await checkedIssue(site)
            let transition = try await selected(fresh)
            guard transition.row["title"] == scope.input["transitionName"],
                  transition.row["from"] == scope.input["from"], transition.row["to"] == scope.input["to"]
            else { throw ComponentAdapterError.conflict }
            let form = try transition.form(scope:scope,issue:fresh)
            let fields = try form.encode(scope.text("values"),approved:scope.text("formVersion"))
            var body: [String:CJ] = ["transition":.object(["id":.string(transition.id)])]
            if !fields.isEmpty { body["fields"] = .object(fields) }
            target = transition.target
            _ = try await send(.post(.object(body)),path + ["transitions"],[])
        case "comment":
            try await permission(["ADD_COMMENTS"],issue:item.id)
            let body = try JiraValue.document(scope.text("message"))
            _ = try await checkedIssue(site)
            let posted = try await send(.post(.object(["body":body])),path + ["comment"],[])
            guard let id = try? JiraScope.id(posted["id"]?.stringValue) else { throw ComponentAdapterError.unknown }
            let result = try await get(["issue",item.id,"comment",id])
            guard result["id"] == .string(id), result["author"]?["accountId"] == .string(scope.subject),
                  result["body"] == body else { throw ComponentAdapterError.unknown }
            comment = id
        case "assign","due":
            let assigning = scope.route.operation == "assign"
            let value = try await edit(item,assigning:assigning)
            let fields: CJ = .object([assigning ? "assignee" : "duedate":value])
            _ = try await checkedIssue(site)
            _ = try await send(.replace(.object(["fields":fields])),path,[])
        default: throw ComponentAdapterError.denied
        }
        let fresh = try await issue(item.id,site:site)
        guard fresh.row["key"] == item.row["key"] else { throw ComponentAdapterError.unknown }
        switch scope.route.operation {
        case "transition":
            guard fresh.statusID == target, fresh.row["state"] == scope.input["to"],
                  fresh.statusID != item.statusID || fresh.row["version"] != item.row["version"]
            else { throw ComponentAdapterError.unknown }
        case "assign":
            guard fresh.row["member"] == scope.input["member"] else { throw ComponentAdapterError.unknown }
        case "due":
            let matches = scope.text("due") == "clear" ? fresh.row["dueKind"] == .string("none")
                                                       : fresh.row["due"] == scope.input["due"]
            guard matches else { throw ComponentAdapterError.unknown }
        default: break
        }
        var row = fresh.row.objectValue ?? [:]
        if let comment { row["comment"] = .string(comment) }
        return output(site,[.object(row)],verified:true)
    }
}
