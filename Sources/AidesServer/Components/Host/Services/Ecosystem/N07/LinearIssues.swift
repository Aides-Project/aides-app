import AidesCore
import Foundation

extension LinearAPI {
    /// IDs are authority. The human identifier and provider URL are for display only.
    func issueRow(_ issue: CJ) throws -> CJ {
        let id = try LinearScope.uuid(issue["id"]?.stringValue)
        let key = try issue.field("identifier")
        let link = try issue.field("url")
        guard issue["team"]?["id"] == .string(scope.team), issue["archivedAt"] == .null,
              issue["trashed"] == .bool(false) || issue["trashed"] == .null,
              let components = URLComponents(string:link), components.scheme == "https",
              components.host == "linear.app", components.user == nil, components.password == nil,
              components.port == nil, components.query == nil, components.fragment == nil,
              components.path.contains("/issue/" + key),
              let priority = issue["priority"]?.intValue, (0...4).contains(priority),
              let state = issue["state"], let assignee = issue["assignee"], let project = issue["project"],
              let cycle = issue["cycle"], let labels = issue["labelIds"]?.arrayValue else {
            throw ComponentAdapterError.denied
        }
        func optionalID(_ value: CJ) throws -> String {
            value == .null ? "" : try LinearScope.uuid(value["id"]?.stringValue)
        }
        let stateID = try LinearScope.uuid(state["id"]?.stringValue)
        let owner = try optionalID(assignee)
        let labelIDs = try labels.map { try LinearScope.uuid($0.stringValue) }
        let version = try issue.field("updatedAt")
        let time = ISO8601DateFormatter()
        time.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard time.date(from:version) != nil || ISO8601DateFormatter().date(from:version) != nil else {
            throw ComponentAdapterError.invalid
        }
        return .object([
            "id":.string(id), "key":.string(key), "link":.string(link),
            "title":.string(try issue.field("title")), "version":.string(version),
            "priority":.string(String(priority)), "state":.string(try state.field("name")),
            "stateId":.string(stateID), "assignee":.string(assignee["name"]?.stringValue ?? ""),
            "assigneeId":.string(owner), "project":.string(project["name"]?.stringValue ?? ""),
            "projectId":.string(try optionalID(project)), "cycleId":.string(try optionalID(cycle)),
            "cycle":.string(cycle["number"]?.intValue.map { "#\($0)" } ?? ""),
            "labels":.string(labelIDs.joined(separator:", ")), "due":.string(issue["dueDate"]?.stringValue ?? "")
        ])
    }

    func issues(blockers: Bool) async throws -> CJ {
        let team = try await team(Self.issues, ["after":after(), "filter":filter(blockers:blockers)])
        let (nodes, next) = try page(team["issues"], maximum:12)
        return try result(team, nodes.map(issueRow), next)
    }

    func issue(_ id: String, comments: Bool = false) async throws -> (team:CJ, row:CJ, raw:CJ) {
        let team = try await team(Self.detail, ["after":after(), "filter":Self.byID(id), "comments":.bool(comments)])
        guard let nodes = team["issues"]?["nodes"]?.arrayValue, nodes.count == 1,
              let issue = nodes.first, issue["id"] == .string(id) else { throw ComponentAdapterError.conflict }
        return try (team, issueRow(issue), issue)
    }

    func detail() async throws -> CJ {
        let id = try LinearScope.uuid(input["id"]?.stringValue)
        let (team, row, raw) = try await issue(id, comments:true)
        let (comments, next) = try page(raw["comments"], maximum:5)
        var values = row.objectValue ?? [:]
        func preview(_ text: String) -> String {
            let bytes = text.utf8
            return bytes.count <= 3072 ? text : String(decoding:bytes.prefix(3072), as:UTF8.self) + "…"
        }
        values["description"] = .string(preview(raw["description"]?.stringValue ?? ""))
        values["nextComments"] = .string(next)
        let replies: [CJ] = try comments.map { comment in
            guard comment["issueId"] == .string(id) else { throw ComponentAdapterError.denied }
            return .object(["id":.string(try comment.field("id")), "body":.string(preview(try comment.field("body"))),
                "author":.string(comment["user"]?["name"]?.stringValue ?? ""),
                "created":.string(try comment.field("createdAt"))])
        }
        var data = try result(team, [.object(values)], next).objectValue ?? [:]
        data["comments"] = .array(replies)
        let output = CJ.object(data)
        guard try JSONEncoder().encode(output).count < 32_000 else { throw ComponentAdapterError.limit }
        return output
    }
}
