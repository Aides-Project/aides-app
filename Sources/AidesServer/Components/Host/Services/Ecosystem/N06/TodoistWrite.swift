import AidesCore
import Foundation

/// Todoist v1 has no conditional task POST. Do not race two approvals on this
/// server, even when the user connected the same identity in different Areas.
actor TodoistMutations {
    static let shared = TodoistMutations()
    private var writing = Set<String>()

    func perform(_ api: TodoistAPI) async throws -> CJ {
        guard writing.insert(api.scope.subject).inserted else { throw ComponentAdapterError.conflict }
        defer { writing.remove(api.scope.subject) }
        return try await api.write()
    }
}

extension TodoistAPI {
    private func fields() throws -> [String:CJ] {
        var body = [String:CJ]()
        let invalid = ComponentAdapterError.invalid
        if scope.operation == "create" || !text("title").isEmpty {
            let title = try input.field("title")
            guard title.count <= 500, !title.contains(where: \.isNewline) else { throw invalid }
            body["content"] = .string(title)
        }
        if !text("notes").isEmpty { body["description"] = input["notes"] }
        let level = text("priority")
        if !level.isEmpty && level != "keep" {
            guard ["P1","P2","P3","P4"].contains(level), let n = Int(level.dropFirst()) else { throw invalid }
            body["priority"] = .int(5-n)
        }
        let tags = text("labels")
        if !tags.isEmpty {
            let labels = tags == "-" ? [] : tags.components(separatedBy:",").map { $0.trimmingCharacters(in:.whitespaces) }
            guard labels.count <= 30, Set(labels.map { $0.lowercased() }).count == labels.count,
                  labels.allSatisfy({ (1...60).contains($0.count) && !$0.contains(where:\.isWhitespace) })
            else { throw invalid }
            body["labels"] = .array(labels.map(CJ.string))
        }
        let due = text("due")
        switch text("schedule") {
        case "", "keep": guard due.isEmpty else { throw invalid }
        case "day":
            guard Self.validDay(due) else { throw invalid }
            body["due_date"] = .string(due)
        case "time":
            guard due.wholeMatch(of:#/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:Z|[+-][0-9]{2}:[0-9]{2})/#) != nil,
                  Self.validDay(String(due.prefix(10))), let date = Self.instant(due) else { throw invalid }
            body["due_datetime"] = .string(date.ISO8601Format())
        case "repeat":
            // The selected mode sets the contract. Todoist interprets the
            // expression. Verify recurrence, language and text on readback.
            guard ["en", "zh"].contains(text("language")), due.count <= 150,
                  !due.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !due.contains(where: \.isNewline),
                  due.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            body["due_string"] = .string(due)
            body["due_lang"] = input["language"]
        default: throw invalid
        }
        guard !body.isEmpty else { throw invalid }
        return body
    }

    private func verify(_ sent: [String:CJ], saved: CJ) throws {
        for (key,value) in sent {
            let match: Bool
            switch key {
            case "due_date":
                match = saved["due"]?["date"] == value && saved["due"]?["is_recurring"] == .bool(false)
            case "due_datetime":
                guard let time = Self.instant(value.text) else { throw ComponentAdapterError.unknown }
                match = Self.instant(saved["due"]?["date"]?.text ?? "") == time &&
                    saved["due"]?["is_recurring"] == .bool(false)
            case "due_string":
                match = saved["due"]?["is_recurring"] == .bool(true) && saved["due"]?["string"] == value
            case "due_lang": match = saved["due"]?["lang"] == value
            case "labels": match = saved["labels"]?.strings.sorted() == value.strings.sorted()
            default: match = saved[key] == value
            }
            if !match { throw ComponentAdapterError.unknown }
        }
    }

    private func section(in target: String) async throws -> String? {
        guard !text("section").isEmpty else { return nil }
        let id = try TodoistScope.identifier(text("section"))
        let section = try await send(["sections",id],[],nil)
        guard section["id"] == .string(id), section["project_id"] == .string(target),
              section["is_archived"] == .bool(false), section["is_deleted"] == .bool(false)
        else { throw ComponentAdapterError.denied }
        return id
    }

    func write() async throws -> CJ {
        let zone = try await accountZone()
        let source = try await projectInfo(project,writing:true)
        let target = scope.destination ?? project
        var body = [String:CJ]()
        let id: String
        var previous: CJ?
        if scope.operation == "create" {
            guard try input["projectVersion"] == .string(stamp(source)) else { throw ComponentAdapterError.conflict }
            body = try fields()
            body["project_id"] = .string(project)
            if let section = try await section(in:project) { body["section_id"] = .string(section) }
            if !text("parent").isEmpty {
                let parent = try await task(text("parent"),in:project)
                guard parent["checked"] == .bool(false),
                      body["section_id"] == nil || body["section_id"] == parent["section_id"]
                else { throw ComponentAdapterError.conflict }
                body["parent_id"] = input["parent"]
            }
            let created = try await send(["tasks"],[],.object(body))
            id = try TodoistScope.identifier(created.field("id"))
            guard created["project_id"] == .string(project), created["checked"] == .bool(false)
            else { throw ComponentAdapterError.unknown }
        } else {
            id = try TodoistScope.identifier(text("id"))
            if let destination = scope.destination {
                _ = try await projectInfo(destination,writing:true)
                // Move accepts exactly one destination field. A section is
                // checked against the selected destination project first.
                if let section = try await section(in:destination) { body["section_id"] = .string(section) }
                else { body["project_id"] = .string(destination) }
            }
            let current = try await task(id,in:project)
            previous = current
            guard try input["version"] == .string(stamp(current)), input["previous"] == current["content"],
                  current["checked"] == .bool(scope.operation == "reopen") else { throw ComponentAdapterError.conflict }
            var path = ["tasks",id]
            switch scope.operation {
            case "edit": body = try fields()
            case "move": path.append("move")
            case "close", "reopen": path.append(scope.operation)
            case "comment":
                let message = try input.field("message")
                guard message.count <= 4096 else { throw ComponentAdapterError.limit }
                let reply = try await send(["comments"],[],.object(["task_id":.string(id),"content":.string(message)]))
                let commentID = try TodoistScope.identifier(reply.field("id"))
                let (comments,_) = try await list("comments",key:"task_id",id:id)
                guard comments.contains(where:{ $0["id"] == .string(commentID) &&
                    $0["content"] == .string(message) && $0["is_deleted"] == .bool(false) &&
                    $0["posted_uid"] == .string(scope.subject) }) else { throw ComponentAdapterError.unknown }
                let saved = try await task(id,in:project)
                let info = try await projectInfo(project)
                var receipt = try row(saved).objectValue ?? [:]
                receipt["comment"] = .string(commentID)
                return try result([.object(receipt)],info:info,zone:zone,verified:true)
            default: throw ComponentAdapterError.denied
            }
            _ = try await send(path,[],.object(body))
        }
        let saved = try await task(id,in:target)
        let info = try await projectInfo(target)
        try verify(body,saved:saved)
        if scope.operation == "close", let oldDue = previous?["due"], oldDue["is_recurring"] == .bool(true) {
            guard saved["checked"] == .bool(false), let next = saved["due"], next["is_recurring"] == .bool(true),
                  let after = next["date"]?.stringValue, let before = oldDue["date"]?.stringValue,
                  try Self.day(next,zone:zone) != nil, after > before
            else { throw ComponentAdapterError.unknown }
        } else if saved["checked"] != .bool(scope.operation == "close") { throw ComponentAdapterError.unknown }
        if scope.operation == "move", saved["due"] != previous?["due"] { throw ComponentAdapterError.unknown }
        return try result([row(saved)],info:info,zone:zone,verified:true)
    }
}
