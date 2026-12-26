import AidesCore
import Foundation

/// Civil dates float. Only a timestamp is converted to the chosen time zone.
enum AsanaDate {
    static func day(_ date: Date, zone: TimeZone) -> String {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year,.month,.day],from:date)
        return String(format:"%04d-%02d-%02d",c.year ?? 0,c.month ?? 0,c.day ?? 0)
    }

    static func valid(_ day: String) -> Bool {
        guard day.wholeMatch(of:/[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let value = try? Date(day + "T00:00:00Z",strategy:.iso8601) else { return false }
        return self.day(value,zone:.gmt) == day
    }

    static func instant(_ value: String) -> Date? {
        guard value.wholeMatch(of:/[0-9-]{10}T[0-2][0-9]:[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,6})?(?:Z|[+-](?:0[0-9]|1[0-4]):[0-5][0-9])/) != nil,
              valid(String(value.prefix(10))), String(value.dropFirst(11).prefix(2)) < "24" else { return nil }
        return (try? Date(value,strategy:.iso8601.time(includingFractionalSeconds:true))) ??
            (try? Date(value,strategy:.iso8601))
    }

    static func deadline(_ task: CJ) throws -> (kind:String, raw:String) {
        if let time = task["due_at"]?.stringValue {
            guard instant(time) != nil else { throw ComponentAdapterError.invalid }
            return ("time",time)
        }
        guard let at = task["due_at"], let on = task["due_on"] else { return ("hidden","") }
        guard at == .null else { throw ComponentAdapterError.invalid }
        if on == .null { return ("none","") }
        guard valid(on.text) else { throw ComponentAdapterError.invalid }
        return ("day",on.text)
    }
}

struct AsanaTask: Sendable {
    static let fields = "name,modified_at,completed,due_at,due_on,workspace,assignee.name," +
        "memberships.project,memberships.section.name,num_subtasks,parent"
    let id: String
    let raw: CJ
    let completed: Bool
    let sections: [String:String]
    let row: [String:CJ]

    init(_ task: CJ, scope: AsanaScope, childOf parent: String? = nil) throws {
        id = try AsanaScope.gid(task["gid"]?.stringValue)
        guard task["workspace"]?["gid"] == .string(scope.workspace),
              let memberships = task["memberships"]?.arrayValue,
              let done = task["completed"]?.boolValue, let name = task["name"]?.stringValue,
              !name.isEmpty, name.count <= 1024, let modified = task["modified_at"]?.stringValue,
              AsanaDate.instant(modified) != nil, let count = task["num_subtasks"]?.intValue, count >= 0
        else { throw ComponentAdapterError.denied }
        var projects = [String:String](), sectionName = ""
        for membership in memberships {
            let project = try AsanaScope.gid(membership["project"]?["gid"]?.stringValue)
            guard projects[project] == nil, let section = membership["section"]
            else { throw ComponentAdapterError.invalid }
            projects[project] = section == .null ? "" : try AsanaScope.gid(section["gid"]?.stringValue)
            if project == scope.project { sectionName = section["name"]?.text ?? "" }
        }
        // Asana subtasks do not inherit the parent project's memberships.
        // They may be shown only through the already checked parent path.
        if let parent {
            guard task["parent"]?["gid"] == .string(parent), parent != id else { throw ComponentAdapterError.denied }
        } else if projects[scope.project] == nil { throw ComponentAdapterError.denied }
        let deadline = try AsanaDate.deadline(task)
        let assignee = task["assignee"] ?? .null
        let member = assignee == .null ? "" : try AsanaScope.gid(assignee["gid"]?.stringValue)
        // Construct a fixed Asana link; never forward provider URLs.
        let link = AsanaScope.origin + "/0/" + scope.project + "/" + id
        var result: [String:CJ] = [
            "id":.string(id),"title":.string(name),"due":.string(deadline.raw),
            "dueKind":.string(deadline.kind),"state":.string(done ? "completed" : "open"),
            "updated":.string(modified),"link":.string(link)
        ]
        if !scope.widget {
            result["section"] = .string(projects[scope.project] ?? "")
            result["sectionName"] = .string(sectionName)
            result["member"] = .string(member)
            result["memberName"] = .string(assignee["name"]?.text ?? "")
            result["mine"] = .bool(member == scope.subject)
            result["subtasks"] = .int(count)
            result["shared"] = .bool(projects.count > 1)
            if parent == nil { result["version"] = .string(try scope.version(task)) }
        }
        sections = projects
        completed = done
        raw = task
        row = result
    }
}
