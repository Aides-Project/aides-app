import AidesCore
import Foundation

extension GoogleTaskAPI {
    private func checkedTitle() throws -> String {
        guard let title = input["title"]?.stringValue, title.utf16.count <= 1024,
              !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              title.rangeOfCharacter(from:.controlCharacters) == nil else { throw ComponentAdapterError.invalid }
        return title
    }

    private func text(_ name: String) -> String { input[name]?.stringValue ?? "" }

    private func current(_ id: String) async throws -> CJ {
        let result = try await send(agent ? .mcp("get_task",["taskId":.string(id)]) : .rest(.get,path + [id],[:],[:]))
        guard result["id"] == .string(id), result["assignmentInfo"] == nil,
              result["deleted"] != .bool(true) else { throw ComponentAdapterError.denied }
        _ = try project(result)
        return result
    }

    private func observed(_ id: String) async throws -> CJ {
        // MCP get_task accepts no list selector. Establish membership before requesting a single task.
        if agent {
            let found = try await scan(lists:false) { row in
                guard row["id"] == .string(id) else { return false }
                let saved = try project(row)
                guard saved["version"] == input["version"] else { throw ComponentAdapterError.conflict }
                return true
            }
            guard found else { throw ComponentAdapterError.denied }
        }
        let raw = try await current(id)
        let row = try project(raw)
        guard row["version"] == input["version"], row["title"] == input["original"] else {
            throw ComponentAdapterError.conflict
        }
        return raw
    }

    private func datePayload(_ key: String, _ date: String) throws -> CJ {
        let value = try Self.day(date)
        if agent { return .string(value) }
        if key == "scheduled" { return .string(value + "T00:00:00.000Z") }
        let parts = value.split(separator:"-").compactMap { Int($0) }
        return .object(["date":.object(["year":.int(parts[0]),"month":.int(parts[1]),"day":.int(parts[2])])])
    }

    private func receipt(_ id: String, deleted: Bool = false) -> CJ {
        .object(["id":.string(id),"resource":.string(resource),"status":.string(deleted ? "deleted" : "verified")])
    }

    private func create(parent: String?) async throws -> CJ {
        var body: [String:CJ] = ["title":.string(try checkedTitle())]
        if !text("scheduled").isEmpty { body[agent ? "scheduledDate" : "due"] = try datePayload("scheduled",text("scheduled")) }
        if !text("deadline").isEmpty { body[agent ? "deadlineDate" : "deadline"] = try datePayload("deadline",text("deadline")) }
        let raw: CJ
        if agent {
            body["taskListId"] = .string(resource)
            if body["scheduledDate"] != nil || body["deadlineDate"] != nil {
                guard TimeZone.knownTimeZoneIdentifiers.contains(text("zone")) || text("zone") == "UTC"
                else { throw ComponentAdapterError.invalid }
                body["timeZone"] = input["zone"]
            }
            raw = try await send(.mcp("create_task",body))
            guard raw["taskListId"] == .string(resource) else { throw ComponentAdapterError.unknown }
        } else {
            var query = [String:String]()
            if let parent {
                let source = try await observed(parent)
                guard source["hidden"] != .bool(true), source["parent"] == nil else { throw ComponentAdapterError.denied }
                query["parent"] = parent
            }
            raw = try await send(.rest(.post(.object(body)),path,query,[:]))
        }
        let id = try Self.id(raw["id"]?.stringValue ?? "")
        let row = try project(await current(id))
        guard row["title"] == input["title"], row["scheduled"] == .string(text("scheduled")),
              row["deadline"] == .string(text("deadline")), row["completed"] == .bool(false),
              row["parent"] == .string(parent ?? "") else { throw ComponentAdapterError.unknown }
        return receipt(id)
    }

    private func position(_ id: String, verify: Bool) async throws -> [String:String] {
        let parent = text("parent"), previous = text("previous")
        var query = [String:String]()
        guard id != parent, id != previous, previous.isEmpty || previous != parent else { throw ComponentAdapterError.invalid }
        if !parent.isEmpty {
            let p = try await current(Self.id(parent))
            guard p["hidden"] != .bool(true), p["parent"] == nil else { throw ComponentAdapterError.denied }
            query["parent"] = parent
        }
        if !previous.isEmpty {
            let p = try await current(Self.id(previous))
            guard p["hidden"] != .bool(true), (p["parent"]?.stringValue ?? "") == parent else { throw ComponentAdapterError.denied }
            query["previous"] = previous
        }
        if verify {
            // Provider position is lexicographic. A move may succeed even if another client
            // reordered a sibling. Check adjacency, including insertion at the front.
            var siblings = [(String,String)]()
            _ = try await scan(lists:false) { item in
                guard (item["parent"]?.stringValue ?? "") == parent, item["hidden"] != .bool(true) else { return false }
                guard let key = item["id"]?.stringValue, let rank = item["position"]?.stringValue else {
                    throw ComponentAdapterError.unknown
                }
                siblings.append((key,rank))
                return false
            }
            siblings.sort { $0.1 < $1.1 }
            guard let n = siblings.firstIndex(where:{ $0.0 == id }),
                  (n == 0 ? "" : siblings[n-1].0) == previous else { throw ComponentAdapterError.unknown }
        }
        return query
    }

    func change(_ operation: String) async throws -> CJ {
        if operation == "create" { return try await create(parent:nil) }
        let id = try Self.id(text("id"))
        if agent && !["edit","complete","reopen"].contains(operation) { throw ComponentAdapterError.denied }
        if operation == "subtask" { return try await create(parent:id) }
        let query = operation == "move" ? try await position(id,verify:false) : [:]
        if operation == "delete" {
            let hasChildren = try await scan(lists:false) { $0["parent"] == .string(id) }
            guard !hasChildren else { throw ComponentAdapterError.denied }
        }
        let raw = try await observed(id)
        let before = try project(raw)
        var headers = [String:String]()
        if !agent {
            let etag = raw["etag"]?.stringValue ?? ""
            let quoted = etag.hasPrefix("\"") ? etag : "\"" + etag + "\""
            guard quoted.wholeMatch(of:/"[^" ]+"/) != nil else { throw ComponentAdapterError.invalid }
            headers["If-Match"] = quoted
        }
        if operation == "delete" {
            guard try await send(.rest(.delete,path + [id],[:],headers)) == .null else { throw ComponentAdapterError.unknown }
            do {
                let remaining = try await send(.rest(.get,path + [id],[:],[:]))
                guard remaining["id"] == .string(id), remaining["deleted"] == .bool(true) else { throw ComponentAdapterError.unknown }
            } catch ComponentAdapterError.conflict {
                // Confirm the list remains accessible. An absent list cannot verify a deletion.
                let list = try await send(.rest(.get,["users","@me","lists",resource],[:],[:]))
                guard list["id"] == .string(resource) else { throw ComponentAdapterError.unknown }
            }
            return receipt(id,deleted:true)
        }
        let call: GoogleTaskCall, key: String, expected: CJ
        switch operation {
        case "move":
            guard raw["hidden"] != .bool(true) else { throw ComponentAdapterError.denied }
            key = "parent"
            expected = .string(text("parent"))
            call = .rest(.post(.object([:])),path + [id,"move"],query,headers)
        case "edit":
            key = "title"
            expected = .string(try checkedTitle())
            call = agent ? .mcp("update_task",["taskId":.string(id),"title":expected,"updateSeries":.bool(false)])
                         : .rest(.patch(.object(["title":expected])),path + [id],[:],headers)
        case "schedule","setdeadline":
            key = operation == "schedule" ? "scheduled" : "deadline"
            let value = text(key)
            expected = .string(value == "-" ? "" : value)
            let field = key == "scheduled" ? "due" : "deadline"
            let clearing: CJ = field == "due" ? .null : .object([:])
            let payload = value == "-" ? clearing : try datePayload(key,value)
            call = .rest(.patch(.object([field:payload])),path + [id],[:],headers)
        case "complete","reopen":
            let complete = operation == "complete"
            key = "completed"
            expected = .bool(complete)
            guard before[key] != expected else { throw ComponentAdapterError.conflict }
            if agent {
                call = .mcp(complete ? "complete_task" : "uncomplete_task",["taskId":.string(id)])
            } else {
                var patch: [String:CJ] = ["status":.string(complete ? "completed" : "needsAction")]
                if !complete { patch["completed"] = .null }
                call = .rest(.patch(.object(patch)),path + [id],[:],headers)
            }
        default: throw ComponentAdapterError.denied
        }
        let result = try await send(call)
        guard result["id"] == .string(id), !agent || result["taskListId"] == .string(resource) else {
            throw ComponentAdapterError.unknown
        }
        let after = try project(await current(id))
        guard after[key] == expected else { throw ComponentAdapterError.unknown }
        if operation == "move" { _ = try await position(id,verify:true) }
        return receipt(id)
    }
}
