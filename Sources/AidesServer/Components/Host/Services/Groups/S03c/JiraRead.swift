import AidesCore
import Foundation

struct JiraIssue {
    static let fields = "project,summary,issuetype,status,updated,duedate,assignee"
    let id: String
    let statusID: String
    let row: CJ

    init(_ issue: CJ, scope: JiraScope, site: JiraSite) throws {
        let id = try JiraScope.id(issue["id"]?.stringValue)
        let key = try JiraValue.line(issue["key"],limit:96)
        guard let fields = issue["fields"], fields["project"]?["id"] == .string(scope.project),
              fields["project"]?["key"] == .string(site.key), key.hasPrefix(site.key + "-"),
              (try? JiraScope.id(String(key.dropFirst(site.key.count + 1)))) != nil
        else { throw ComponentAdapterError.denied }
        let status = try JiraScope.id(fields["status"]?["id"]?.stringValue)
        let updated = try JiraValue.line(fields["updated"])
        guard updated.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:?[0-9]{2})/) != nil
        else { throw ComponentAdapterError.invalid }
        var display: [String:CJ] = [
            "id":.string(id),"title":.string(try JiraValue.line(fields["summary"],limit:1024)),
            "key":.string(key),"link":.string(site.url + "/browse/" + key),
            "state":.string(try JiraValue.line(fields["status"]?["name"])),
            "updated":.string(updated),"due":.string(""),"dueKind":.string("hidden")
        ]
        if let due = fields["duedate"] {
            if due == .null { display["dueKind"] = .string("none") }
            else {
                display["dueKind"] = .string("day")
                display["due"] = .string(try JiraValue.date(due.text))
            }
        }
        if !scope.widget {
            if let assignee = fields["assignee"] {
                let member = assignee == .null ? "" : try JiraScope.user(assignee["accountId"]?.stringValue)
                display["member"] = .string(member)
                display["memberName"] = assignee == .null ? .string("") : .string(try JiraValue.line(assignee["displayName"]))
                display["mine"] = .bool(member == scope.subject)
            }
            display["type"] = .string(try JiraScope.id(fields["issuetype"]?["id"]?.stringValue))
            display["typeName"] = .string(try JiraValue.line(fields["issuetype"]?["name"]))
            display["version"] = .string(try scope.version([.object(display),.string(status)]))
        }
        self.id = id
        self.statusID = status
        self.row = .object(display)
    }
}

struct JiraAPI: Sendable {
    let scope: JiraScope
    let now: Date
    let send: @Sendable (ServiceCommand,[String],[URLQueryItem]) async throws -> CJ

    func get(_ path: [String], _ params: [String:String] = [:]) async throws -> CJ {
        try Task.checkCancellation()
        let query = params.sorted(by:{ $0.key < $1.key }).map { URLQueryItem(name:$0.key,value:$0.value) }
        return try await send(.get,scope.base + path,query)
    }

    func authorize() async throws -> JiraSite {
        let user = try await send(.get,["me"],[])
        guard user["account_id"] == .string(scope.subject) else { throw ComponentAdapterError.denied }
        let resources = try await send(.get,["oauth","token","accessible-resources"],[])
        _ = try JiraSite.authorize(scope,resources:resources)
        let info = try await get(["project",scope.project])
        return try JiraSite(scope:scope,resources:resources,project:info)
    }

    func output(_ site: JiraSite, _ rows: [CJ], partial: Bool = false, next: String = "",
                form: String? = nil, verified: Bool = false) -> CJ {
        var result: [String:CJ] = [
            "status":.string(partial ? "partial" : rows.isEmpty && form == nil ? "empty" : "ok"),
            "resource":.string(scope.resource),"items":.array(rows),"project":.string(site.name),
            "site":.string(site.url),"asOf":.string(now.ISO8601Format()),"next":.string(next)
        ]
        if let form { result["formVersion"] = .string(form) }
        if verified { result["verified"] = .bool(true) }
        return .object(result)
    }

    /// Issue IDs are site-wide. Prove project membership before requesting
    /// detail or workflow data, then verify the project in the fresh response.
    func issue(_ id: String, site: JiraSite, created: Bool = false) async throws -> JiraIssue {
        _ = try JiraScope.id(id)
        if !created {
            let proof = try await get(["search","jql"],["jql":"project = " + scope.project + " AND id = " + id,
                "fields":"project","maxResults":"1","reconcileIssues":id])
            guard let rows = proof["issues"]?.arrayValue, rows.count == 1, rows[0]["id"] == .string(id),
                  rows[0]["fields"]?["project"]?["id"] == .string(scope.project)
            else { throw ComponentAdapterError.denied }
        }
        let raw = try await get(["issue",id],["fields":JiraIssue.fields])
        guard raw["id"] == .string(id) else { throw ComponentAdapterError.denied }
        return try JiraIssue(raw,scope:scope,site:site)
    }

    func issues(_ site: JiraSite) async throws -> CJ {
        let period = scope.widget ? "upcoming" : scope.input["period"]?.text ?? "all"
        let page = scope.text("page")
        let zone = scope.text("zone")
        guard ["all","mine","upcoming"].contains(period),
              let zone = TimeZone(identifier:zone.isEmpty ? "UTC" : zone),
              let target = Int(page.isEmpty ? "1" : page), (1...10).contains(target)
        else { throw ComponentAdapterError.invalid }
        var clauses = ["project = " + scope.project]
        if period != "all" { clauses.append("statusCategory != Done") }
        if period == "mine" { clauses.append("assignee = currentUser()") }
        if !scope.text("member").isEmpty {
            clauses.append("assignee = \"" + (try JiraScope.user(scope.text("member"))) + "\"")
        }
        var through = scope.text("through")
        if period == "upcoming" && through.isEmpty {
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = zone
            guard let end = calendar.date(byAdding:.day,value:7,to:now) else { throw ComponentAdapterError.invalid }
            let parts = calendar.dateComponents([.year,.month,.day],from:end)
            through = String(format:"%04d-%02d-%02d",parts.year ?? 0,parts.month ?? 0,parts.day ?? 0)
        }
        if !through.isEmpty { clauses.append("duedate <= \"" + (try JiraValue.date(through)) + "\"") }
        let path = ["search","jql"]
        var params = ["jql":clauses.joined(separator:" AND ") + " ORDER BY duedate ASC, key ASC",
                      "fields":JiraIssue.fields,"maxResults":"25"]
        var seen = Set<String>()
        var pages = try ServicePagination(initial:ServiceEndpoint(official:JiraScope.origin).url(segments:scope.base + path),
                                          maxPages:11)
        for index in 1...target {
            let result = try await get(path,params)
            guard let rows = result["issues"]?.arrayValue, rows.count <= 25 else { throw ComponentAdapterError.invalid }
            let entries: [CJ] = try rows.map { item in
                let issue = try JiraIssue(item,scope:scope,site:site)
                guard seen.insert(issue.id).inserted else { throw ComponentAdapterError.conflict }
                guard period != "mine" || issue.row["mine"] == .bool(true),
                      scope.text("member").isEmpty || item["fields"]?["assignee"]?["accountId"] == scope.input["member"],
                      through.isEmpty || (issue.row["dueKind"] == .string("day") &&
                            (issue.row["due"]?.text ?? "") <= through)
                else { throw ComponentAdapterError.conflict }
                return issue.row
            }
            let next = result["nextPageToken"]?.stringValue
            guard result["isLast"]?.boolValue == (next == nil),
                  result["nextPageToken"] == nil || next != nil
            else { throw ComponentAdapterError.invalid }
            if let next {
                guard next.utf8.count <= 4096, !next.contains("://"), next.utf8.allSatisfy({ (33...126).contains($0) })
                else { throw ComponentAdapterError.invalid }
                try pages.advance(cursor:next)
                params["nextPageToken"] = next
            }
            if index == target {
                return output(site,entries,partial:next != nil || index > 1,
                              next:next != nil && index < 10 ? String(index + 1) : "")
            }
            guard next != nil else { throw ComponentAdapterError.conflict }
        }
        throw ComponentAdapterError.invalid
    }

    func members(_ id: String, assigning: Bool) async throws -> [CJ] {
        var params = ["issueId":id,"maxResults":"25"]
        if assigning { params["accountId"] = try JiraScope.user(scope.text("member")) }
        else { params["query"] = try JiraValue.line(scope.input["query"],limit:400) }
        let list = try await get(["user","assignable","search"],params)
        guard let rows = list.arrayValue, rows.count <= 25 else { throw ComponentAdapterError.invalid }
        return try rows.filter { $0["active"] == .bool(true) }.map {
            .object(["id":.string(try JiraScope.user($0["accountId"]?.stringValue)),
                     "title":.string(try JiraValue.line($0["displayName"]))])
        }
    }

    func comments(_ id: String, site: JiraSite) async throws -> CJ {
        let result = try await get(["issue",id,"comment"],["orderBy":"-created","maxResults":"20"])
        guard let rows = result["comments"]?.arrayValue, rows.count <= 20, result["startAt"] == .int(0),
              let total = result["total"]?.intValue, total >= rows.count else { throw ComponentAdapterError.invalid }
        var partial = rows.count != total
        let visible: [CJ] = try rows.compactMap { comment in
            let id = try JiraScope.id(comment["id"]?.stringValue)
            guard let blocks = comment["body"]?["content"]?.arrayValue else { partial = true; return nil }
            let lines = blocks.map { block in
                (block["content"]?.list ?? []).compactMap { node -> String? in
                    guard node["type"] == .string("text") else { partial = true; return nil }
                    return node["text"]?.stringValue
                }.joined()
            }
            let body = lines.joined(separator:"\n")
            guard !body.isEmpty, body.utf8.count <= 8192 else { partial = true; return nil }
            return .object(["id":.string(id),"title":.string(body)])
        }
        return output(site,visible,partial:partial)
    }
}
