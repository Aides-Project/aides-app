import AidesCore
import Foundation

struct GoogleTaskAPI: Sendable {
    typealias Exchange = @Sendable (GoogleTaskCall) async throws -> CJ
    let resource: String
    let input: CJ
    let agent: Bool
    let today: String
    let account: String
    let canWrite: Bool
    let binding: String
    let send: Exchange
    var path: [String] { ["lists",resource,"tasks"] }

    init(selector: String?, input: CJ, agent: Bool, today: String, binding: String = "",
         account: String = "", canWrite: Bool = false, send: @escaping Exchange) throws {
        guard let fields = input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }),
              input["resource"]?.stringValue == selector, !agent || selector != nil else { throw ComponentAdapterError.denied }
        if agent, let selector, ["~default","~lists"].contains(selector) {
            resource = selector
        } else {
            resource = try selector.map(Self.id) ?? ""
        }
        self.input = input
        self.agent = agent
        self.today = today
        self.binding = binding
        self.account = account
        self.canWrite = canWrite
        self.send = send
    }

    static func id(_ value: String) throws -> String {
        guard value.wholeMatch(of:/[A-Za-z0-9_+=-]{1,256}/) != nil else { throw ComponentAdapterError.invalid }
        return value
    }

    static func day(_ value: String) throws -> String {
        let p = value.split(separator:"-").compactMap { Int($0) }
        guard value.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil, p.count == 3, p[0] > 0,
              DateComponents(year:p[0],month:p[1],day:p[2]).isValidDate(in:Calendar(identifier:.gregorian))
        else { throw ComponentAdapterError.invalid }
        return value
    }

    static func dates(_ raw: CJ, agent: Bool) throws -> (String,String) {
        var planned = "", deadline = ""
        if agent {
            if let value = raw["scheduledDate"] { planned = try day(value.stringValue ?? "") }
            if let value = raw["deadlineDate"] { deadline = try day(value.stringValue ?? "") }
        } else {
            if let due = raw["due"] {
                guard let value = due.stringValue,
                      value.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})/) != nil
                else { throw ComponentAdapterError.invalid }
                // A date on Google's calendar grid. Never shift it through a local time zone.
                planned = try day(String(value.prefix(10)))
            }
            if let value = raw["deadline"], value != .object([:]) {
                guard let date = value["date"], let year = date["year"]?.intValue, (1...9999).contains(year),
                      let month = date["month"]?.intValue, (1...12).contains(month),
                      let d = date["day"]?.intValue, (1...31).contains(d) else { throw ComponentAdapterError.invalid }
                deadline = try day(String(format:"%04d-%02d-%02d",year,month,d))
            }
        }
        return (planned,deadline)
    }

    func project(_ raw: CJ) throws -> CJ {
        let id = try Self.id(raw["id"]?.stringValue ?? "")
        guard raw["deleted"] == nil || raw["deleted"] == .bool(false),
              raw["hidden"] == nil || raw["hidden"]?.boolValue != nil,
              let version = raw[agent ? "lastModified" : "etag"]?.stringValue,
              !version.isEmpty, version.utf8.count <= 256,
              let title = (raw["title"] ?? .string("")).stringValue, title.utf16.count <= 1024,
              let parent = (raw[agent ? "parentTaskId" : "parent"] ?? .string("")).stringValue
        else { throw ComponentAdapterError.invalid }
        if !parent.isEmpty { _ = try Self.id(parent) }
        let completed: Bool
        let position: String
        if agent {
            guard raw["taskListId"] == .string(resource),
                  let flag = (raw["completed"] ?? .bool(false)).boolValue else { throw ComponentAdapterError.denied }
            completed = flag
            position = raw["position"]?.intValue.map(String.init) ?? ""
        } else {
            guard let status = raw["status"]?.stringValue, ["needsAction","completed"].contains(status)
            else { throw ComponentAdapterError.invalid }
            completed = status == "completed"
            position = raw["position"]?.stringValue ?? ""
        }
        guard position.utf8.count <= 256 else { throw ComponentAdapterError.invalid }
        let (scheduled,deadline) = try Self.dates(raw,agent:agent)
        let fingerprint = try JSONEncoder().encode([binding,agent ? "mcp" : "rest",resource,id,version])
        return .object([
            "id":.string(id),"resource":.string(resource),"source":.string("Google Tasks"),
            "version":.string(ComponentAdapterHost.digest(fingerprint)), "title":.string(title),
            "scheduled":.string(scheduled),"deadline":.string(deadline),
            "status":.string(completed ? "completed" : "needsAction"),"completed":.bool(completed),
            "parent":.string(parent),"position":.string(position),"hidden":raw["hidden"] ?? .bool(false)
        ])
    }

    func run(_ operation: String) async throws -> CJ {
        if resource == "~lists" || operation == "directory" {
            guard agent, operation == "directory", resource == "~lists" else { throw ComponentAdapterError.denied }
            return try await directory()
        }
        guard (operation == "lists") == resource.isEmpty else { throw ComponentAdapterError.denied }
        if operation == "tasks" || operation == "lists" { return try await browse(lists:operation == "lists") }
        return try await change(operation)
    }

    // list_task_lists accepts pageSize only. Return a partial receipt when the
    // service reports more lists or the private turn would exceed its byte budget.
    private func directory() async throws -> CJ {
        let raw = try await send(.mcp("list_task_lists",["pageSize":.int(100)]))
        guard raw.objectValue != nil, raw["error"] == nil,
              let lists = (raw["taskLists"] ?? .array([])).arrayValue, lists.count <= 100,
              var more = (raw["hasMoreItems"] ?? .bool(false)).boolValue else { throw ComponentAdapterError.invalid }
        var ids = Set<String>(), items = [CJ](), size = 0
        for list in lists {
            guard let id = list["id"]?.stringValue, let title = list["title"]?.stringValue,
                  title.utf16.count <= 1024, ids.insert(id).inserted else { throw ComponentAdapterError.invalid }
            if id != "~default" { _ = try Self.id(id) }
            let item = CJ.object(["resource":.string(id),"title":.string(title)])
            size += try JSONEncoder().encode(item).count
            if size > 7100 { more = true; break }
            items.append(item)
        }
        return .object(["items":.array(items),"status":.string(more ? "partial" : "ok")])
    }

    func page(lists: Bool, token: String) async throws -> ([CJ],String) {
        try Task.checkCancellation()
        let result: CJ
        if agent {
            guard !lists else { throw ComponentAdapterError.denied }
            var args: [String:CJ] = ["filter":.object(["taskListId":.string(resource),"state":.string("ALL")]),
                                     "pageSize":.int(100)]
            if !token.isEmpty { args["pageToken"] = .string(token) }
            result = try await send(.mcp("list_tasks",args))
        } else {
            var query = ["maxResults":"100"]
            if !lists {
                query["showCompleted"] = "true"
                query["showHidden"] = "true"
                query["showDeleted"] = "true"
                query["showAssigned"] = "false"
            }
            if !token.isEmpty { query["pageToken"] = token }
            result = try await send(.rest(.get,lists ? ["users","@me","lists"] : path,query,[:]))
        }
        guard result.objectValue != nil, result["error"] == nil,
              let rows = (result[agent ? "tasks" : "items"] ?? .array([])).arrayValue, rows.count <= 100,
              let next = (result["nextPageToken"] ?? .string("")).stringValue, next.utf8.count <= 2048,
              next.rangeOfCharacter(from:.controlCharacters) == nil, !next.contains("://")
        else { throw ComponentAdapterError.invalid }
        return (rows,next)
    }

    /// Page tokens stay inside the invocation and cannot be replayed on another list.
    /// A bounded scan is never reported as a complete list.
    func scan(lists: Bool, visit: (CJ) throws -> Bool) async throws -> Bool {
        var seen = Set<String>(), tokens = Set<String>(), token = ""
        for _ in 0..<24 {
            let (rows,next) = try await page(lists:lists,token:token)
            for row in rows {
                let id = try Self.id(row["id"]?.stringValue ?? "")
                guard seen.insert(id).inserted else { throw ComponentAdapterError.conflict }
                if !lists && row["deleted"] == .bool(true) { continue }
                if try visit(row) { return true }
            }
            if next.isEmpty { return false }
            guard tokens.insert(next).inserted else { throw ComponentAdapterError.invalid }
            token = next
        }
        throw ComponentAdapterError.limit
    }

    func browse(lists: Bool) async throws -> CJ {
        let filter = input["filter"]?.stringValue ?? "all"
        let start = input["offset"]?.stringValue ?? ""
        guard ["all","scheduled","overdue","undated"].contains(filter),
              let offset = Int(start.isEmpty ? "0" : start), (0..<2400).contains(offset)
        else { throw ComponentAdapterError.invalid }
        var items = [CJ](), skipped = 0, bytes = 0
        let more = try await scan(lists:lists) { raw in
            let row: CJ
            if lists {
                guard let title = raw["title"]?.stringValue, title.utf16.count <= 1024 else { throw ComponentAdapterError.invalid }
                row = .object(["resource":raw["id"] ?? .null,"title":.string(title)])
            } else {
                row = try project(raw)
                let deadline = row["deadline"]?.stringValue ?? ""
                if filter == "scheduled" && row["scheduled"] == .string("") { return false }
                if filter == "undated" && !deadline.isEmpty { return false }
                if filter == "overdue" && (row["completed"] == .bool(true) || deadline.isEmpty || deadline >= today) { return false }
            }
            if skipped < offset { skipped += 1; return false }
            bytes += try JSONEncoder().encode(row).count
            if items.count >= 25 || bytes > (agent ? 7100 : 30000) {
                guard !items.isEmpty else { throw ComponentAdapterError.limit }
                return true
            }
            items.append(row)
            return false
        }
        let next = CJ.string(more ? String(offset + items.count) : "")
        if lists {
            items = items.map { row in
                var cells = row.objectValue ?? [:]
                cells["next"] = next
                return .object(cells)
            }
        }
        var response: [String:CJ] = ["items":.array(items),"resource":.string(resource),
                                    "status":.string(more ? "partial" : "ok"),"next":next]
        if !agent && !lists {
            response["account"] = .string(account)
            response["canWrite"] = .bool(canWrite)
        }
        return .object(response)
    }
}
