import AidesCore
import Foundation

struct AsanaAPI: Sendable {
    let scope: AsanaScope
    let now: Date
    let send: @Sendable (ServiceCommand,[String],[URLQueryItem]) async throws -> CJ
    var project: String { scope.project }
    func text(_ field: String) -> String { scope.input[field]?.text ?? "" }

    func get(_ path: [String], _ fields: String) async throws -> CJ {
        let response = try await send(.get,path,[.init(name:"opt_fields",value:fields)])
        guard let object = response["data"], object.objectValue != nil else { throw ComponentAdapterError.invalid }
        return object
    }

    func authorize() async throws -> CJ {
        let identity = try await get(["users","me"],"workspaces")
        guard identity["gid"] == .string(scope.subject),
              identity["workspaces"]?.list.contains(where:{ $0["gid"] == .string(scope.workspace) }) == true
        else { throw ComponentAdapterError.denied }
        return try await projectInfo()
    }

    func projectInfo() async throws -> CJ {
        let info = try await get(["projects",project],"workspace,name,archived,modified_at")
        guard info["gid"] == .string(project), info["workspace"]?["gid"] == .string(scope.workspace),
              info["archived"] == .bool(false), info["name"]?.text.isEmpty == false,
              AsanaDate.instant(info["modified_at"]?.text ?? "") != nil else { throw ComponentAdapterError.denied }
        return info
    }

    func task(_ id: String) async throws -> AsanaTask {
        let response = try await get(["tasks",AsanaScope.gid(id)],AsanaTask.fields)
        guard response["gid"] == .string(id) else { throw ComponentAdapterError.denied }
        return try AsanaTask(response,scope:scope)
    }

    /// Offsets remain in this host invocation. Rebuild only the original path
    /// and query, even if next_page also contains a URL or relative path.
    func list(_ path: [String], _ fields: String, limit: Int = 10) async throws -> (rows:[CJ], partial:Bool) {
        var pages = try ServicePagination(initial:ServiceEndpoint(official:AsanaScope.base).url(segments:path),
                                          maxPages:limit + 1)
        var rows = [CJ](), byID = [String:CJ](), cursor: String?
        for _ in 0..<limit {
            try Task.checkCancellation()
            var query = [URLQueryItem(name:"limit",value:"50"),.init(name:"opt_fields",value:fields)]
            if let cursor { query.append(.init(name:"offset",value:cursor)) }
            let page = try await send(.get,path,query)
            guard let entries = page["data"]?.arrayValue, entries.count <= 50,
                  let next = page["next_page"] else { throw ComponentAdapterError.invalid }
            for entry in entries {
                let id = try AsanaScope.gid(entry["gid"]?.stringValue)
                if let previous = byID[id] {
                    guard previous == entry else { throw ComponentAdapterError.conflict }
                } else {
                    rows.append(entry)
                    byID[id] = entry
                }
            }
            if next == .null { return (rows,false) }
            guard let offset = next["offset"]?.stringValue, (1...2048).contains(offset.utf8.count),
                  offset.utf8.allSatisfy({ (33...126).contains($0) }), !offset.contains("://")
            else { throw ComponentAdapterError.invalid }
            try pages.advance(cursor:offset)
            cursor = offset
        }
        return (rows,true)
    }

    func result(_ rows: [CJ], info: CJ, partial: Bool = false, next: String = "",
                verified: Bool = false, progress: (Int,Int,Bool)? = nil) throws -> CJ {
        var output: [String:CJ] = [
            "status":.string(partial ? "partial" : rows.isEmpty ? "empty" : "ok"),
            "resource":.string(scope.resource),"project":info["name"] ?? .string(""),
            "asOf":.string(now.ISO8601Format()),"items":.array(rows),"next":.string(next)
        ]
        if !scope.widget && scope.additional.isEmpty { output["projectVersion"] = .string(try scope.version(info)) }
        if verified { output["verified"] = .bool(true) }
        if let (done,total,incomplete) = progress, !scope.widget {
            output["completed"] = .int(done)
            output["total"] = .int(total)
            output["progressPartial"] = .bool(incomplete)
        }
        return .object(output)
    }

    func tasks(info: CJ) async throws -> CJ {
        let period = scope.widget ? "upcoming" : scope.input["period"]?.text ?? "all"
        guard ["all","mine","upcoming"].contains(period),
              let zone = TimeZone(identifier:text("zone").isEmpty ? "UTC" : text("zone")),
              let page = Int(text("page").isEmpty ? "1" : text("page")), (1...10).contains(page),
              text("through").isEmpty || AsanaDate.valid(text("through"))
        else { throw ComponentAdapterError.invalid }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        var through = text("through")
        if period == "upcoming" && through.isEmpty {
            guard let end = calendar.date(byAdding:.day,value:7,to:now) else { throw ComponentAdapterError.invalid }
            through = AsanaDate.day(end,zone:zone)
        }
        let scan = try await board(info)
        var matches = [(date:String, id:String, row:CJ)](), completed = 0
        for (task,name,resource) in scan.rows {
            let entry = task.raw
            if task.completed { completed += 1 }
            if period != "all" && task.completed { continue }
            let assignee = entry["assignee"]?["gid"]?.text
            if period == "mine" && assignee != scope.subject { continue }
            if !text("member").isEmpty && assignee != text("member") { continue }
            if !text("section").isEmpty && task.sections[project] != text("section") { continue }
            let due = task.row["due"]?.text ?? ""
            let date = AsanaDate.instant(due).map { AsanaDate.day($0,zone:zone) } ?? due
            if !through.isEmpty && (date.isEmpty || date > through) { continue }
            var row = task.row
            row["projectResource"] = .string(resource)
            row["projectName"] = .string(name)
            matches.append((date.isEmpty ? "9999-12-31" : date,task.id,.object(row)))
        }
        if period != "all" { matches.sort { ($0.date,$0.id) < ($1.date,$1.id) } }
        let size = scope.widget ? 6 : 50
        let more = matches.count > page * size
        let rows = matches.dropFirst((page - 1) * size).prefix(size).map(\.row)
        return try result(rows,info:scan.info,partial:scan.partial || more,next:more && !scope.widget ? String(page + 1) : "",
                          progress:(completed,scan.rows.count,scan.partial))
    }

    /// The first selected project owns the displayed row and task version.
    /// Conflicting snapshots of a shared task require a fresh read.
    private func board(_ primary: CJ) async throws -> (rows:[(AsanaTask,String,String)],info:CJ,partial:Bool) {
        var seen = [String:AsanaTask](), ordered = [(AsanaTask,String,String)]()
        let projects = try [scope] + scope.additional.map { try scope.selecting($0) }
        var names = [String](), partial = false
        for selected in projects {
            let source = AsanaAPI(scope:selected,now:now,send:send)
            let info = selected.resource == scope.resource ? primary : try await source.projectInfo()
            let name = try info.field("name")
            names.append(name)
            let page = try await list(["projects",selected.project,"tasks"],AsanaTask.fields,
                                      limit:10 / projects.count)
            partial = partial || page.partial
            for item in page.rows {
                let task = try AsanaTask(item,scope:selected)
                if let previous = seen[task.id] {
                    guard previous.raw == task.raw else { throw ComponentAdapterError.conflict }
                } else {
                    seen[task.id] = task
                    ordered.append((task,name,selected.resource))
                }
            }
        }
        let info: CJ = projects.count == 1 ? primary : .object(["name":.string(names.joined(separator:" · "))])
        return (ordered,info,partial)
    }

    func read() async throws -> CJ {
        let info = try await authorize()
        let id = text("id")
        switch scope.operation {
        case "tasks": return try await tasks(info:info)
        case "detail": return try await result([.object(task(id).row)],info:info)
        case "sections":
            let page = try await list(["projects",project,"sections"],"name,project")
            let rows = try page.rows.map { value -> CJ in
                guard value["project"]?["gid"] == .string(project),
                      let name = value["name"]?.stringValue, !name.isEmpty
                else { throw ComponentAdapterError.denied }
                return .object(["id":.string(try value.field("gid")),"title":.string(name)])
            }
            return try result(Array(rows.prefix(100)),info:info,partial:page.partial || rows.count > 100)
        case "comments","subtasks":
            let parent = try await task(id)
            let comments = scope.operation == "comments"
            let fields = comments ? "created_at,resource_subtype,target,text" : AsanaTask.fields
            let page = try await list(["tasks",id,comments ? "stories" : "subtasks"],fields)
            let rows = try page.rows.compactMap { value -> CJ? in
                if !comments { return .object(try AsanaTask(value,scope:scope,childOf:id).row) }
                guard value["resource_subtype"] == .string("comment_added") else { return nil }
                guard value["target"]?["gid"] == .string(id), let message = value["text"]?.stringValue,
                      (1...8192).contains(message.count), let created = value["created_at"]?.stringValue,
                      AsanaDate.instant(created) != nil else { throw ComponentAdapterError.invalid }
                return .object(["id":.string(try value.field("gid")),"title":.string(message),"updated":.string(created)])
            }
            guard try await task(id).raw == parent.raw else { throw ComponentAdapterError.conflict }
            return try result(Array(rows.prefix(50)),info:info,partial:page.partial || rows.count > 50)
        default: throw ComponentAdapterError.denied
        }
    }
}
