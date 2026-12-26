import AidesCore
import Foundation

struct GraphTaskAPI: Sendable {
    let scope: GraphTaskScope
    let now: Date
    let send: @Sendable (ServiceCommand, [String], [URLQueryItem], String?) async throws -> ServiceResponse

    let lists = ["me","todo","lists"]
    let listFields = "id,displayName,isShared,isOwner"
    var tasks: [String] { lists + [scope.resource,"tasks"] }
    var input: CJ { scope.input }

    static func valid(_ query: [URLQueryItem], for original: [URLQueryItem]) -> Bool {
        let extra = query.filter { !original.contains($0) }
        guard query.count == original.count + 1, Set(query.map(\.name)).count == query.count,
              extra.count == 1, let cursor = extra.first, let value = cursor.value else { return false }
        switch cursor.name {
        case "$skip": return value.wholeMatch(of:/[1-9][0-9]{0,8}/) != nil
        case "$skiptoken": return (1...4096).contains(value.utf8.count) && !value.contains("://") &&
            value.rangeOfCharacter(from:.controlCharacters) == nil
        default: return false
        }
    }

    /// The UI gets a row offset into a fresh bounded scan. Graph links stay
    /// inside this invocation. Reject path, scope and query changes, loops,
    /// and conflicting duplicates, even on the last page.
    func page(_ path: [String], fields: String, checklist: Bool = false,
              project: (CJ) throws -> CJ?) async throws -> ([CJ],String) {
        let query = [URLQueryItem(name:"$select",value:fields),.init(name:"$top",value:"50")]
        let endpoint = try ServiceEndpoint(official:EcoE02b.base)
        var pages = try ServicePagination(initial:endpoint.url(segments:path,query:query),maxPages:32)
        var link: String?, rows = [CJ](), seen = [String:CJ](), count = 0, bytes = 0
        repeat {
            try Task.checkCancellation()
            let response = try await send(.get,path,query,link)
            let page = try OutlookOAuth.json(response)
            guard let entries = page["value"]?.arrayValue, entries.count <= 50 else { throw ComponentAdapterError.invalid }
            for item in entries {
                let id = try GraphTask.identifier(item.field("id"))
                if let prior = seen[id] {
                    guard prior == item else { throw ComponentAdapterError.conflict }
                    continue
                }
                seen[id] = item
                guard let projected = try project(item) else { continue }
                count += 1
                guard count > scope.offset else { continue }
                bytes += try JSONEncoder().encode(projected).count
                if bytes > 24_000 || rows.count == 100 {
                    guard !rows.isEmpty, !checklist else { throw ComponentAdapterError.limit }
                    return (rows,String(scope.offset + rows.count))
                }
                rows.append(projected)
            }
            guard let next = page["@odata.nextLink"] else { break }
            guard let raw = next.stringValue else { throw ComponentAdapterError.invalid }
            let checked = try pages.next(raw,on:endpoint)
            guard let parameters = URLComponents(url:checked,resolvingAgainstBaseURL:false)?.queryItems,
                  Self.valid(parameters,for:query) else { throw ServiceTransportError.pagination }
            link = raw
        } while true
        return (rows,"")
    }

    func listRow(_ item: CJ) throws -> CJ {
        let title = try item.field("displayName")
        guard title.count <= 1024, let shared = item["isShared"]?.boolValue,
              let owner = item["isOwner"]?.boolValue else { throw ComponentAdapterError.invalid }
        return .object(["title":.string(title),"id":.string(try GraphTask.identifier(item.field("id"))),
                        "shared":.bool(shared),"owner":.bool(owner)])
    }

    func list() async throws -> CJ {
        let reply = try await send(.get,lists + [scope.resource],[.init(name:"$select",value:listFields)],nil)
        let result = try listRow(OutlookOAuth.json(reply))
        guard result["id"] == .string(scope.resource) else { throw ComponentAdapterError.denied }
        return result
    }

    func fetch(_ id: String) async throws -> ServiceResponse {
        try await send(.get,tasks + [GraphTask.identifier(id)],[.init(name:"$select",value:GraphTask.fields)],nil)
    }

    func current(_ version: String) async throws -> GraphTask {
        let id = try GraphTask.identifier(input.field("id"))
        let response = try await fetch(id)
        if response.status == 404 { throw ComponentAdapterError.conflict }
        let task = try GraphTask(OutlookOAuth.json(response))
        guard task.id == id, input["previous"] == .string(task.title),
              input["version"] == .string(try task.version(version)) else { throw ComponentAdapterError.conflict }
        return task
    }

    func read() async throws -> CJ {
        if scope.operation == "lists" {
            let (rows,next) = try await page(lists,fields:listFields,project:listRow)
            let items = rows.map { row -> CJ in
                var values = row.objectValue ?? [:]
                values["next"] = .string(next)
                return .object(values)
            }
            return .object(["items":.array(items),"next":.string(next)])
        }
        let info = try await list(), version = try scope.version(info)
        if scope.operation == "checklist" {
            let task = try await current(version)
            let (items,_) = try await page(tasks + [task.id,"checklistItems"],fields:"id,displayName,isChecked",
                                            checklist:true) { entry in
                let title = try entry.field("displayName")
                guard let checked = entry["isChecked"]?.boolValue, title.count <= 1024 else {
                    throw ComponentAdapterError.invalid
                }
                return .object(["id":.string(try entry.field("id")),"title":.string(title),"checked":.bool(checked)])
            }
            return .object(["items":.array(items)])
        }
        guard scope.operation == "tasks" else { throw ComponentAdapterError.denied }
        let filter = try input.field("filter")
        let (rows,next) = try await page(tasks,fields:GraphTask.fields) {
            try GraphTask($0).row(resource:scope.resource,listVersion:version,now:now,filter:filter)
        }
        return .object(["items":.array(rows),"resource":.string(scope.resource),"next":.string(next),
                        "account":.string(scope.account),"list":.string(try info.field("title")),
                        "shared":info["shared"] ?? .null,"canWrite":.bool(scope.canWrite),"listVersion":.string(version)])
    }
}
