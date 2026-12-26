import AidesCore
import Foundation

struct TodoistAPI: Sendable {
    let scope: TodoistScope
    let now: Date
    let send: @Sendable ([String], [URLQueryItem], CJ?) async throws -> CJ
    var input: CJ { scope.input }
    var project: String { scope.project }

    func text(_ key: String) -> String { input[key]?.text ?? "" }

    /// Never use host-local civil days. A floating due date follows Todoist's
    /// account time zone, but an absolute timestamp can cross midnight.
    func accountZone() async throws -> TimeZone {
        let me = try await send(["user"], [], nil)
        guard me["id"] == .string(scope.subject), me["is_deleted"] != .bool(true),
              let name = me["tz_info"]?["timezone"]?.stringValue, let zone = TimeZone(identifier:name)
        else { throw ComponentAdapterError.denied }
        return zone
    }

    func projectInfo(_ id: String, writing: Bool = false) async throws -> CJ {
        let item = try await send(["projects",id], [], nil)
        guard item["id"] == .string(id), item["is_archived"] == .bool(false),
              item["is_deleted"] == .bool(false), item["name"]?.stringValue != nil,
              !writing || (item["is_frozen"] == .bool(false) &&
                ["ADMIN","CREATOR","READ_WRITE"].contains(item["role"]?.text ?? ""))
        else { throw ComponentAdapterError.denied }
        return item
    }

    /// The page number shown in the UI indexes a fresh bounded query. Provider
    /// cursors are never exposed to the client or accepted as input.
    func list(_ endpoint: String, key: String, id: String) async throws -> ([CJ], Bool) {
        var rows = [CJ](), seen = [String:CJ](), cursor: String?, history = Set<String>()
        for _ in 0..<16 {
            var query = [URLQueryItem(name:key,value:id), .init(name:"limit",value:"100")]
            if let cursor { query.append(.init(name:"cursor",value:cursor)) }
            let page = try await send([endpoint],query,nil)
            guard let entries = page["results"]?.arrayValue, entries.count <= 100,
                  let next = page["next_cursor"] else { throw ComponentAdapterError.invalid }
            for row in entries {
                let identity = try TodoistScope.identifier(row.field("id"))
                if let previous = seen[identity] {
                    guard previous == row else { throw ComponentAdapterError.conflict }
                    continue
                }
                if endpoint == "comments" {
                    // The v1 task-scoped comments endpoint can omit task_id.
                    for field in ["task_id","item_id"] where row[field] != nil && row[field] != .string(id) {
                        throw ComponentAdapterError.denied
                    }
                    guard row["project_id"] == nil || row["project_id"] == .string(project)
                    else { throw ComponentAdapterError.denied }
                } else if row["project_id"] != .string(id) { throw ComponentAdapterError.denied }
                seen[identity] = row
                rows.append(row)
            }
            if next == .null { return (rows,false) }
            guard let value = next.stringValue, (1...2048).contains(value.utf8.count),
                  !value.contains("://"), !value.contains(where: { $0.isNewline }),
                  history.insert(value).inserted else { throw ComponentAdapterError.invalid }
            cursor = value
        }
        return (rows,true)
    }

    func stamp(_ item: CJ) throws -> String {
        try TaskBasis.fingerprint([.string(scope.generation.uuidString),.string(scope.subject),item] as [CJ])
    }

    func task(_ id: String, in target: String) async throws -> CJ {
        let value = try await send(["tasks",TodoistScope.identifier(id)],[],nil)
        guard value["id"] == .string(id), value["project_id"] == .string(target),
              value["is_deleted"] == .bool(false), value["checked"]?.boolValue != nil,
              value["updated_at"]?.stringValue != nil else { throw ComponentAdapterError.denied }
        return value
    }

    func row(_ item: CJ) throws -> CJ {
        let id = try TodoistScope.identifier(item.field("id"))
        guard item["is_deleted"] == .bool(false), let done = item["checked"]?.boolValue,
              let priority = item["priority"]?.intValue, (1...4).contains(priority),
              let labels = item["labels"]?.arrayValue, labels.count == item["labels"]?.strings.count
        else { throw ComponentAdapterError.invalid }
        let due = item["due"] ?? .null
        if due != .null {
            guard due["date"]?.stringValue != nil, due["is_recurring"]?.boolValue != nil else {
                throw ComponentAdapterError.invalid
            }
        }
        let title = try item.field("content")
        var fields: [String:CJ] = [
            "id":.string(id), "version":.string(try stamp(item)), "title":.string(title),
            "priority":.string("P" + String(5 - priority)), "labels":.string(labels.map(\.text).joined(separator:", ")),
            "section":.string(item["section_id"]?.text ?? ""), "parent":.string(item["parent_id"]?.text ?? ""),
            "due":.string(due["date"]?.text ?? ""), "zone":.string(due["timezone"]?.text ?? ""),
            "rule":.string(due["is_recurring"] == .bool(true) ? due["string"]?.text ?? "" : ""),
            "done":.bool(done), "updated":.string(try item.field("updated_at"))
        ]
        if !scope.widget && !scope.agent { fields["notes"] = .string(item["description"]?.text ?? "") }
        if scope.widget { fields = fields.filter { ["title","priority","due","zone"].contains($0.key) } }
        return .object(fields)
    }

    static func instant(_ string: String) -> Date? {
        (try? Date(string,strategy:.iso8601)) ?? (try? Date(string,strategy:.iso8601.time(includingFractionalSeconds:true)))
    }

    static func civilDay(_ date: Date, zone: TimeZone) -> String {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year,.month,.day],from:date)
        return String(format:"%04d-%02d-%02d",c.year ?? 0,c.month ?? 0,c.day ?? 0)
    }

    static func validDay(_ string: String) -> Bool {
        guard string.utf8.count == 10, let date = instant(string + "T00:00:00Z") else { return false }
        return civilDay(date,zone:.gmt) == string
    }

    static func day(_ due: CJ?, zone: TimeZone) throws -> String? {
        guard let due, due != .null else { return nil }
        let raw = try due.field("date")
        if let date = instant(raw) { return civilDay(date,zone:zone) }
        guard validDay(raw) || (raw.contains("T") && instant(raw + "Z") != nil) else {
            throw ComponentAdapterError.invalid
        }
        if let name = due["timezone"]?.stringValue, raw.contains("T") {
            guard let from = TimeZone(identifier:name) else { throw ComponentAdapterError.invalid }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier:"en_US_POSIX")
            formatter.timeZone = from
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
            guard let date = formatter.date(from:String(raw.prefix(19))) else { throw ComponentAdapterError.invalid }
            return civilDay(date,zone:zone)
        }
        return String(raw.prefix(10))
    }

    func result(_ rows: [CJ], info: CJ, zone: TimeZone, partial: Bool = false,
                verified: Bool = false, next: String = "") throws -> CJ {
        let status = verified ? "verified" : partial ? "partial" : rows.isEmpty ? "empty" : "ok"
        return .object(["status":.string(status), "resource":.string(try info.field("id")),
            "project":.string(try info.field("name")), "projectVersion":.string(try stamp(info)),
            "timezone":.string(zone.identifier), "asOf":.string(now.ISO8601Format()),
            "items":.array(rows), "next":.string(next)])
    }

    func read() async throws -> CJ {
        let zone = try await accountZone(), info = try await projectInfo(project)
        switch scope.operation {
        case "detail":
            let selected = try await task(text("id"),in:project)
            return try result([row(selected)],info:info,zone:zone)
        case "sections":
            let (sections,partial) = try await list("sections",key:"project_id",id:project)
            let active = sections.filter { $0["is_archived"] == .bool(false) && $0["is_deleted"] == .bool(false) }
            return try result(active.prefix(100).map {
                .object(["id":.string(try $0.field("id")), "title":.string(try $0.field("name"))])
            },info:info,zone:zone,partial:partial || active.count > 100)
        case "comments":
            let id = text("id")
            _ = try await task(id,in:project)
            let (comments,partial) = try await list("comments",key:"task_id",id:id)
            _ = try await task(id,in:project)
            let live = comments.filter { $0["is_deleted"] == .bool(false) }
            return try result(live.prefix(50).map {
                .object(["id":.string(try $0.field("id")), "title":.string($0["content"]?.text ?? ""),
                         "posted":.string(try $0.field("posted_at"))])
            },info:info,zone:zone,partial:partial || live.count > 50)
        case "tasks":
            if !text("task").isEmpty && !scope.widget {
                let item = try await task(text("task"),in:project)
                return try result([row(item)],info:info,zone:zone)
            }
            let (tasks,partial) = try await list("tasks",key:"project_id",id:project)
            let period = scope.widget ? "agenda" : input["period"]?.text ?? "project"
            let today = Self.civilDay(now,zone:zone)
            let size = scope.widget ? 6 : scope.agent ? 12 : 40
            guard ["agenda","today","upcoming","project"].contains(period),
                  let page = Int(text("page").isEmpty ? "1" : text("page")), (1...160).contains(page)
            else { throw ComponentAdapterError.invalid }
            var matches = [(day:String, item:CJ)]()
            for task in tasks {
                guard task["checked"] == .bool(false), task["is_deleted"] == .bool(false)
                else { throw ComponentAdapterError.invalid }
                if !text("section").isEmpty && task["section_id"] != input["section"] { continue }
                if !text("label").isEmpty && task["labels"]?.strings.contains(text("label")) != true { continue }
                if !text("search").isEmpty, try !task.field("content").localizedCaseInsensitiveContains(text("search")) { continue }
                let day = try Self.day(task["due"],zone:zone)
                if period == "today" && day != today { continue }
                if period == "agenda" && (day == nil || (day ?? "") > today) { continue }
                if period == "upcoming" && (day ?? "") <= today { continue }
                matches.append((day ?? "9999-12-31",task))
            }
            matches.sort { lhs,rhs in
                if lhs.day != rhs.day { return lhs.day < rhs.day }
                let l = lhs.item["priority"]?.intValue ?? 0, r = rhs.item["priority"]?.intValue ?? 0
                if l != r { return l > r }
                return (lhs.item["id"]?.text ?? "") < (rhs.item["id"]?.text ?? "")
            }
            let more = matches.count > page * size
            let rows = try matches.dropFirst((page-1)*size).prefix(size).map { try row($0.item) }
            return try result(rows,info:info,zone:zone,partial:partial || more,next:more ? String(page+1) : "")
        default: throw ComponentAdapterError.denied
        }
    }
}
