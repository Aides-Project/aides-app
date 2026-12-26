import AidesCore
import Foundation

extension AsanaAPI {
    private func validateTarget() async throws {
        switch scope.operation {
        case "move":
            let section = try await get(["sections",text("section")],"project,name")
            guard section["project"]?["gid"] == .string(project),
                  section["gid"] == scope.input["section"], section["name"] == scope.input["sectionName"]
            else { throw ComponentAdapterError.conflict }
        case "assign":
            if text("member") == "none" {
                guard text("memberName") == "none" else { throw ComponentAdapterError.invalid }
                return
            }
            // A reassignment can grant access. Only current members of this
            // project are eligible, and both ID and reviewed name must match.
            let target = try await get(["projects",project],"workspace,archived,members.name")
            guard target["gid"] == .string(project), target["workspace"]?["gid"] == .string(scope.workspace),
                  target["archived"] == .bool(false),
                  target["members"]?.list.contains(where:{
                      $0["gid"] == scope.input["member"] && $0["name"] == scope.input["memberName"]
                  }) == true else { throw ComponentAdapterError.denied }
        default: break
        }
    }

    private func change(_ current: AsanaTask) throws -> [String:CJ] {
        let input = scope.input
        switch scope.operation {
        case "complete","reopen":
            guard current.completed == (scope.operation == "reopen") else { throw ComponentAdapterError.conflict }
            return ["completed":.bool(!current.completed)]
        case "assign":
            guard current.raw["assignee"] != nil else { throw ComponentAdapterError.denied }
            let member: CJ = text("member") == "none" ? .null : .string(text("member"))
            guard current.raw["assignee"]?["gid"] ?? .null != member else { throw ComponentAdapterError.conflict }
            return ["assignee":member]
        case "due":
            let previous = try AsanaDate.deadline(current.raw)
            guard previous.kind != "hidden" else { throw ComponentAdapterError.denied }
            let due = text("due")
            if due == "clear" {
                guard previous.kind != "none" else { throw ComponentAdapterError.conflict }
                return [previous.kind == "time" ? "due_at" : "due_on":.null]
            }
            if AsanaDate.valid(due) { return ["due_on":.string(due)] }
            guard let instant = AsanaDate.instant(due), !due.contains(".") else { throw ComponentAdapterError.invalid }
            return ["due_at":.string(instant.ISO8601Format())]
        case "move":
            guard current.sections[project] != text("section") else { throw ComponentAdapterError.conflict }
            return ["task":.string(current.id)]
        case "comment":
            let message = try input.field("message")
            guard message.count <= 4096 else { throw ComponentAdapterError.limit }
            return ["text":.string(message)]
        default: throw ComponentAdapterError.denied
        }
    }

    /// The provider does not expose an atomic compare-and-set. Re-read the
    /// selected task last, send only the edited field and verify one receipt.
    func write() async throws -> CJ {
        let info = try await authorize()
        let op = scope.operation
        if op == "create" {
            guard try scope.input["projectVersion"] == .string(scope.version(info)) else {
                throw ComponentAdapterError.conflict
            }
            let title = try scope.input.field("title")
            guard title.count <= 512, !title.contains(where:\.isNewline) else { throw ComponentAdapterError.invalid }
            let data = CJ.object(["name":.string(title),"projects":.array([.string(project)])])
            let reply = try await send(.post(.object(["data":data])),["tasks"],[.init(name:"opt_fields",value:"name")])
            let id = try AsanaScope.gid(reply["data"]?["gid"]?.stringValue)
            let saved = try await task(id)
            guard saved.row["title"] == .string(title), saved.sections.count == 1, !saved.completed
            else { throw ComponentAdapterError.unknown }
            return try await result([.object(saved.row)],info:projectInfo(),verified:true)
        }
        try await validateTarget()
        let current = try await task(text("id"))
        guard current.row["version"] == scope.input["version"], current.row["title"] == scope.input["previous"]
        else { throw ComponentAdapterError.conflict }
        let fields = try change(current)
        let envelope = CJ.object(["data":.object(fields)])
        var sections = current.sections
        var comment: String?
        switch op {
        case "move":
            let reply = try await send(.post(envelope),["sections",text("section"),"addTask"],[])
            guard reply["data"]?.objectValue != nil else { throw ComponentAdapterError.unknown }
            sections[project] = text("section")
        case "comment":
            let reply = try await send(.post(envelope),["tasks",current.id,"stories"],
                                       [.init(name:"opt_fields",value:"resource_subtype")])
            let id = try AsanaScope.gid(reply["data"]?["gid"]?.stringValue)
            let story = try await get(["stories",id],"resource_subtype,target,created_by,text")
            guard story["gid"] == .string(id), story["resource_subtype"] == .string("comment_added"),
                  story["target"]?["gid"] == .string(current.id),
                  story["created_by"]?["gid"] == .string(scope.subject),
                  story["text"] == fields["text"] else { throw ComponentAdapterError.unknown }
            comment = id
        default:
            let reply = try await send(.replace(envelope),["tasks",current.id],[.init(name:"opt_fields",value:"name")])
            guard reply["data"]?["gid"] == .string(current.id) else { throw ComponentAdapterError.unknown }
        }
        let saved = try await task(current.id)
        guard saved.sections == sections else { throw ComponentAdapterError.unknown }
        let verified: Bool
        switch op {
        case "assign":
            verified = saved.raw["assignee"] != nil && (saved.raw["assignee"]?["gid"] ?? .null) == fields["assignee"]
        case "due":
            let due = try AsanaDate.deadline(saved.raw)
            if text("due") == "clear" { verified = due.kind == "none" }
            else if let stamp = fields["due_at"] {
                verified = due.kind == "time" && AsanaDate.instant(due.raw) == AsanaDate.instant(stamp.text)
            } else { verified = due.kind == "day" && due.raw == text("due") }
        case "complete","reopen": verified = fields["completed"] == .bool(saved.completed)
        case "move": verified = saved.row["sectionName"] == scope.input["sectionName"]
        case "comment": verified = comment != nil
        default: verified = false
        }
        guard verified else { throw ComponentAdapterError.unknown }
        var row = saved.row
        if let comment { row["comment"] = .string(comment) }
        return try await result([.object(row)],info:projectInfo(),verified:true)
    }
}
