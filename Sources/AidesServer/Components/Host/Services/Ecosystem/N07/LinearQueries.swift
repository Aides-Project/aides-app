import AidesCore
import Foundation

/// Only static documents can reach the transport. Variables are built below, never
/// decoded wholesale from a caller. Restrict detail reads to the selected team.
struct LinearAPI: Sendable {
    let scope: LinearScope
    let input: CJ
    let send: @Sendable (ServiceCommand) async throws -> CJ

    static let issues: StaticString = """
    query Issues($team: String!, $filter: IssueFilter!, $after: String) {
      viewer { id active app organization { id } }
      team(id:$team) {
        id name organization { id name } archivedAt
        issues(first:12, after:$after, filter:$filter, orderBy:updatedAt) {
          pageInfo { hasNextPage endCursor }
          nodes {
            id identifier title updatedAt url dueDate priority archivedAt trashed team { id }
            state { id name type } assignee { id name }
            project { id name } cycle { id number } labelIds
          }
        }
      }
    }
    """
    static let detail: StaticString = """
    query Detail($team: String!, $filter: IssueFilter!, $after: String, $comments: Boolean!) {
      viewer { id active app organization { id } }
      team(id:$team) {
        id name organization { id name } archivedAt
        issues(first:1, filter:$filter) {
          nodes {
            id identifier title updatedAt url dueDate priority archivedAt trashed team { id }
            state { id name type } assignee { id name }
            project { id name } cycle { id number } labelIds
            description @include(if:$comments)
            comments(first:5, after:$after) @include(if:$comments) {
              pageInfo { hasNextPage endCursor }
              nodes { id issueId body createdAt user { name } }
            }
          }
        }
      }
    }
    """
    static let directory: StaticString = """
    query Directory($team:String!, $after:String, $states:Boolean!, $members:Boolean!,
                    $projects:Boolean!, $cycles:Boolean!, $labels:Boolean!,
                    $state:WorkflowStateFilter, $member:UserFilter) {
      viewer { id active app organization { id } }
      team(id:$team) {
        id name organization { id name } archivedAt
        states(first:25, after:$after, filter:$state) @include(if:$states) {
          pageInfo { hasNextPage endCursor } nodes { id name type archivedAt }
        }
        members(first:25, after:$after, filter:$member) @include(if:$members) {
          pageInfo { hasNextPage endCursor } nodes { id name active app }
        }
        projects(first:25, after:$after) @include(if:$projects) {
          pageInfo { hasNextPage endCursor } nodes { id name }
        }
        cycles(first:25, after:$after) @include(if:$cycles) {
          pageInfo { hasNextPage endCursor } nodes { id number name startsAt endsAt }
        }
        labels(first:25, after:$after) @include(if:$labels) {
          pageInfo { hasNextPage endCursor } nodes { id name }
        }
      }
    }
    """

    func text(_ key: String, limit: Int = 128) throws -> String {
        guard let value = input[key] else { return "" }
        guard let text = value.stringValue, text.utf8.count <= limit, !text.contains("\0") else {
            throw ComponentAdapterError.invalid
        }
        return text
    }

    static func byID(_ id: String) -> CJ { .object(["id": .object(["eq": .string(id)])]) }

    func filter(blockers: Bool) throws -> CJ {
        var filter = [String:CJ]()
        let mode = blockers ? "blockers" : try text("mode")
        guard ["", "all", "open", "active", "blockers", "blocked"].contains(mode) else {
            throw ComponentAdapterError.invalid
        }
        for field in ["project", "cycle", "assignee", "state", "label"] {
            let value = try text(field)
            if value.isEmpty { continue }
            let byID = Self.byID(try LinearScope.uuid(value))
            if field == "label" { filter["labels"] = .object(["some": byID]) }
            else { filter[field] = byID }
        }
        if ["active", "blockers"].contains(mode) {
            guard filter["cycle"] == nil else { throw ComponentAdapterError.invalid }
            filter["cycle"] = .object(["isActive": .object(["eq": .bool(true)])])
        }
        if ["blocked", "blockers"].contains(mode) {
            filter["hasBlockedByRelations"] = .object(["eq": .bool(true)])
        }
        if mode != "all" {
            var state = filter["state"]?.objectValue ?? [:]
            state["type"] = .object(["nin": .array([.string("completed"), .string("canceled")])])
            filter["state"] = .object(state)
        }
        var range = [String:CJ]()
        for (key, op) in [("from", "gte"), ("through", "lte")] {
            let value = try text(key)
            if value.isEmpty { continue }
            let format = DateFormatter()
            format.locale = Locale(identifier:"en_US_POSIX")
            format.timeZone = TimeZone(secondsFromGMT: 0)
            format.dateFormat = "yyyy-MM-dd"
            guard let date = format.date(from:value), format.string(from:date) == value else {
                throw ComponentAdapterError.invalid
            }
            range[op] = .string(value)
        }
        if let start = range["gte"]?.stringValue, let end = range["lte"]?.stringValue, start > end {
            throw ComponentAdapterError.invalid
        }
        if !range.isEmpty { filter["dueDate"] = .object(range) }
        let title = try text("title")
        if !title.isEmpty { filter["title"] = .object(["containsIgnoreCase": .string(title)]) }
        return .object(filter)
    }

    func after() throws -> CJ {
        let cursor = try text("cursor", limit: 2048)
        if cursor.isEmpty { return .null }
        guard Self.cursor(cursor) else { throw ComponentAdapterError.invalid }
        return .string(cursor)
    }

    static func cursor(_ text: String) -> Bool {
        text.wholeMatch(of: #/[A-Za-z0-9_+=./-]{1,2048}/#) != nil
    }

    func page(_ box: CJ?, maximum: Int) throws -> ([CJ], String) {
        guard let items = box?["nodes"]?.arrayValue, items.count <= maximum,
              let page = box?["pageInfo"], let more = page["hasNextPage"]?.boolValue else {
            throw ComponentAdapterError.invalid
        }
        let ids = try items.map { try LinearScope.uuid($0["id"]?.stringValue) }
        guard Set(ids).count == ids.count else { throw ComponentAdapterError.invalid }
        if !more { return (items, "") }
        guard !items.isEmpty, let next = page["endCursor"]?.stringValue,
              Self.cursor(next), input["cursor"] != .string(next) else { throw ComponentAdapterError.invalid }
        return (items, next)
    }

    func team(_ document: StaticString, _ variables: [String:CJ]) async throws -> CJ {
        var vars = variables
        vars["team"] = .string(scope.team)
        return try await scope.validate(send(.graphql(document, variables: .object(vars))))
    }

    func directory(_ kind: String, exact: String? = nil) async throws -> CJ {
        let groups = ["states", "members", "projects", "cycles", "labels"]
        guard groups.contains(kind) else { throw ComponentAdapterError.invalid }
        var vars = Dictionary(uniqueKeysWithValues: groups.map { ($0, CJ.bool(kind == $0)) })
        vars["after"] = try after()
        if let exact { vars[kind == "states" ? "state" : "member"] = Self.byID(exact) }
        let team = try await team(Self.directory, vars)
        let (nodes, next) = try page(team[kind], maximum:25)
        let rows: [CJ] = try nodes.compactMap { node in
            let id = try node.field("id")
            if let exact, exact != id { throw ComponentAdapterError.denied }
            if kind == "members", node["active"] != .bool(true) || node["app"] != .bool(false) { return nil }
            if kind == "states", node["archivedAt"] != .null { return nil }
            var name = node["name"]?.stringValue ?? ""
            if kind == "cycles" {
                guard let number = node["number"]?.intValue else { throw ComponentAdapterError.invalid }
                let start = try node.field("startsAt").prefix(10)
                let end = try node.field("endsAt").prefix(10)
                let title = name.isEmpty ? "#\(number)" : "#\(number) \(name)"
                name = ServiceRowText.qualified(title, by: "\(start) – \(end)")
            }
            guard !name.isEmpty else { throw ComponentAdapterError.invalid }
            return .object(["id": .string(id), "title": .string(name), "choice": .string(ServiceRowText.qualified(name, by: id))])
        }
        return try result(team, rows, next)
    }

    func result(_ team: CJ, _ items: [CJ], _ next: String = "", verified: Bool = false) throws -> CJ {
        guard let organization = team["organization"] else { throw ComponentAdapterError.denied }
        let source = try organization.field("name") + " / " + team.field("name")
        let status = verified ? "verified" : (!next.isEmpty ? "partial" : (items.isEmpty ? "empty" : "ok"))
        let result = CJ.object(["resource": .string(scope.resource), "source": .string(source),
            "asOf": .string(Date.now.ISO8601Format()), "status": .string(status), "next": .string(next),
            "items": .array(items)])
        guard try JSONEncoder().encode(result).count < 32_000 else { throw ComponentAdapterError.limit }
        return result
    }
}
