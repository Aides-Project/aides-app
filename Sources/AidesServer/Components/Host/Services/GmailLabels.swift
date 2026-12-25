import AidesCore
import Foundation

extension GmailMail {
    static func display(_ text: String?) -> String {
        let bounded = String((text ?? "").unicodeScalars.prefix(512))
        return ComponentContentText.safe(bounded,multiline:false) ? bounded : "…"
    }

    func directory() async throws -> [CJ] {
        let page = try await get(["labels"])
        guard let labels = page["labels"]?.arrayValue, labels.count <= 500 else { throw ComponentAdapterError.limit }
        var ids = Set<String>()
        for label in labels {
            let name = try label.field("name")
            guard try ids.insert(Self.remote(label)).inserted, ["user","system"].contains(label["type"]?.text),
                  name == Self.display(name), !name.isEmpty else { throw ComponentAdapterError.invalid }
        }
        return labels
    }

    func labelStamp(_ row: CJ) throws -> String {
        try stamp(["label",Self.remote(row),row.field("name"),row.field("type")])
    }

    func folders() async throws -> CJ {
        let items = try await directory().map { row -> CJ in
            let id = try Self.remote(row)
            var values: [String:CJ] = try ["id":.string(issue("label",id)), "name":.string(row.field("name")),
                                            "kind":.string("label"),"version":.string(labelStamp(row))]
            if row["type"] == .string("system") { values["role"] = .string(id.lowercased()) }
            return .object(values)
        }
        return .object(["status":.string(items.isEmpty ? "empty" : "ok"),"items":.array(items)])
    }

    func editLabel() async throws -> CJ {
        let id: String = try resolve("label",input.field("id"))
        let all = try await directory()
        let current = try await get(["labels",id])
        guard current["id"] == .string(id), current["type"] == .string("user"),
              try labelStamp(current) == input.field("version"), let old = current["name"]?.stringValue,
              !all.contains(where:{ $0["name"]?.text.hasPrefix(old + "/") == true })
        else { throw ComponentAdapterError.conflict }
        if session.route.operation == "folderdelete" {
            guard current["messagesTotal"] == .int(0), current["threadsTotal"] == .int(0) else {
                throw ComponentAdapterError.conflict
            }
            let reply = try await checked(session.send(.delete,path:["labels",id]),write:true)
            // Gmail documents an empty JSON object. A no-content response
            // still requires the identical read-back before reporting success.
            let deleted = reply.status == 200 && (try? GmailOAuth.json(reply)) == .object([:])
            guard deleted || ([200,204].contains(reply.status) && reply.body.isEmpty),
                  try await !directory().contains(where:{ $0["id"] == .string(id) })
            else { throw ComponentAdapterError.unknown }
            return .object(["status":.string("verified")])
        }
        let name = try input.field("name")
        guard name == name.trimmingCharacters(in:.whitespaces), !name.isEmpty, name.utf8.count <= 128,
              name == Self.display(name), !name.contains("/"),
              !all.contains(where:{ $0["name"]?.text.lowercased() == name.lowercased() })
        else { throw ComponentAdapterError.invalid }
        let reply = try await checked(session.send(.patch(.object(["name":.string(name)])),path:["labels",id]),write:true)
        let updated = try GmailOAuth.json(reply), row = try await get(["labels",id])
        guard updated["id"] == .string(id), row["id"] == .string(id), row["name"] == .string(name),
              row["type"] == .string("user") else { throw ComponentAdapterError.unknown }
        return try .object(["status":.string("verified"),"name":.string(name),"id":.string(input.field("id")),
                            "version":.string(labelStamp(row))])
    }

    func change() async throws -> CJ {
        let trash = session.route.operation == "trash"
        let op = try trash ? "trash" : input.field("change")
        guard (op == "move") == (input["destination"] != nil), op != "trash" || trash
        else { throw ComponentAdapterError.denied }
        var add = Set<String>(), remove = Set<String>()
        switch op {
        case "star": add.insert("STARRED")
        case "unstar": remove.insert("STARRED")
        case "read": remove.insert("UNREAD")
        case "unread": add.insert("UNREAD")
        case "archive": remove.insert("INBOX")
        case "move":
            let destination: String = try resolve("label",input.field("destination"))
            guard try await directory().contains(where:{ $0["id"] == .string(destination) && $0["type"] == .string("user") })
            else { throw ComponentAdapterError.denied }
            add.insert(destination)
            remove.insert("INBOX")
        case "trash","restore": break
        default: throw ComponentAdapterError.invalid
        }
        let before = try await selected(), id = try Self.remote(before)
        let prior = try Self.labels(before)
        guard !prior.contains("DRAFT"), prior.contains("TRASH") == (op == "restore"),
              op != "archive" || prior.contains("INBOX") else { throw ComponentAdapterError.conflict }
        let response: ServiceResponse
        if trash || op == "restore" { response = try await session.gmailTrash(id,restore:!trash) }
        else {
            let args: CJ = .object(["addLabelIds":.array(add.map(CJ.string)),"removeLabelIds":.array(remove.map(CJ.string))])
            response = try await session.send(.post(args),path:["messages",id,"modify"])
        }
        let changed = try await GmailOAuth.json(checked(response,write:true))
        guard changed["id"] == .string(id) else { throw ComponentAdapterError.unknown }
        let row = try await message(id), labels = try Self.labels(row)
        guard labels.contains("TRASH") == trash, !labels.contains("DRAFT"),
              trash || op == "restore" || labels == prior.union(add).subtracting(remove)
        else { throw ComponentAdapterError.unknown }
        return try .object(["status":.string("verified"),"id":.string(input.field("id")),"version":.string(version(row)),
                            "unread":.bool(labels.contains("UNREAD")),"starred":.bool(labels.contains("STARRED")),
                            "folder":.string(Self.folder(labels))])
    }

    static func folder(_ labels: Set<String>) -> String {
        ["TRASH","SPAM","DRAFT","INBOX","SENT"].first(where:labels.contains) ?? "ALL"
    }
}
