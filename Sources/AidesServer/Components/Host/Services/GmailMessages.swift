import AidesCore
import Foundation

extension GmailMail {
    static func header(_ payload: CJ, _ key: String) throws -> String {
        guard let values = payload["headers"]?.arrayValue, values.count <= 256 else { throw ComponentAdapterError.invalid }
        let rows = values.filter { $0["name"]?.text.lowercased() == key.lowercased() }
        guard rows.count <= 1 else { throw ComponentAdapterError.invalid }
        return rows.first?["value"]?.stringValue ?? ""
    }

    private func summary(_ row: CJ) throws -> CJ {
        let labels = try Self.labels(row)
        guard let payload = row["payload"], let seconds = Double(try row.field("internalDate")),
              (0...253402300799000).contains(seconds) else { throw ComponentAdapterError.invalid }
        let time = ISO8601DateFormatter().string(from:Date(timeIntervalSince1970:seconds / 1000))
        let message = try CJ.object(["id":.string(issue("message",Self.remote(row))),"version":.string(version(row)),
            "account":.string(Self.display(account.name)),"thread":.string(issue("thread",Self.remote(row,"threadId"))),
            "sender":.string(Self.display(Self.header(payload,"From"))),"date":.string(time),
            "subject":.string(Self.display(Self.header(payload,"Subject"))),"folder":.string(Self.folder(labels)),
            "unread":.bool(labels.contains("UNREAD")),"starred":.bool(labels.contains("STARRED"))])
        try WorkspaceMailIndex.current?.record(row: message, object: Self.remote(row),
                                               revision: Self.remote(row, "historyId"))
        return message
    }

    func thread() async throws -> CJ {
        let selected = try await selected(), thread = try Self.remote(selected,"threadId")
        let body = try await get(["threads",thread],Self.metadata)
        guard body["id"] == .string(thread), let rows = body["messages"]?.arrayValue, rows.count <= 50,
              let same = rows.first(where:{ $0["id"] == selected["id"] }),
              try version(same) == version(selected), rows.allSatisfy({ $0["threadId"] == .string(thread) })
        else { throw ComponentAdapterError.conflict }
        return try .object(["status":.string("ok"),"items":.array(rows.map(summary))])
    }

    private func query() throws -> String {
        var terms = [String]()
        for (key,value) in input.objectValue ?? [:] {
            if key == "unread" {
                guard let flag = value.boolValue else { throw ComponentAdapterError.invalid }
                if flag { terms.append("is:unread") }
                continue
            }
            guard let text = value.stringValue else { throw ComponentAdapterError.invalid }
            if text.isEmpty { continue }
            switch key {
            case "keyword","sender":
                guard text.utf8.count <= 256, ComponentContentText.safe(text,multiline:false),
                      !text.contains("\""), !text.contains("\\"), !text.trimmingCharacters(in:.whitespaces).isEmpty
                else { throw ComponentAdapterError.invalid }
                terms.append((key == "sender" ? "from:" : "") + "\"" + text + "\"")
            case "after","before":
                let parser = ISO8601DateFormatter(), date = text + "T00:00:00Z"
                guard let parsed = parser.date(from:date), parser.string(from:parsed) == date
                else { throw ComponentAdapterError.invalid }
                terms.append(key + ":" + String(Int(parsed.timeIntervalSince1970)))
            case "folder","cursor": break
            default: throw ComponentAdapterError.invalid
            }
        }
        if let after = input["after"]?.stringValue, let before = input["before"]?.stringValue,
           !before.isEmpty, after >= before { throw ComponentAdapterError.invalid }
        return terms.sorted().joined(separator:" ")
    }

    private struct Cursor: Codable {
        let query: String
        let next: String
    }

    func list() async throws -> CJ {
        let folder = input["folder"]?.stringValue ?? ""
        let label: String = try folder.isEmpty ? "INBOX" : resolve("label",folder)
        let term = try query(), digest = try stamp(["filter",label,term])
        var args = [URLQueryItem(name:"labelIds",value:label),URLQueryItem(name:"maxResults",value:"25")]
        if ["SPAM","TRASH"].contains(label) { args.append(.init(name:"includeSpamTrash",value:"true")) }
        if !term.isEmpty { args.append(.init(name:"q",value:term)) }
        var current: String?
        if let token = input["cursor"]?.stringValue, !token.isEmpty {
            let page: Cursor = try resolve("page",token)
            guard page.query == digest else { throw ComponentAdapterError.denied }
            current = page.next
            args.append(.init(name:"pageToken",value:page.next))
        }
        let page = try await get(["messages"],args)
        guard let rows = (page["messages"] ?? .array([])).arrayValue, rows.count <= 25 else { throw ComponentAdapterError.limit }
        var items = [CJ](), seen = Set<String>()
        for entry in rows {
            let id = try Self.remote(entry)
            guard seen.insert(id).inserted else { throw ComponentAdapterError.invalid }
            let row = try await message(id)
            guard try Self.labels(row).contains(label), row["threadId"] == entry["threadId"],
                  try input["unread"] != .bool(true) || Self.labels(row).contains("UNREAD")
            else { throw ComponentAdapterError.conflict }
            items.append(try summary(row))
        }
        var result: [String:CJ] = ["status":.string(items.isEmpty ? "empty" : "ok"),"items":.array(items)]
        if page["nextPageToken"] != nil {
            let token = try page.field("nextPageToken")
            guard !token.isEmpty, token != current else { throw ComponentAdapterError.invalid }
            result["next"] = .string(try issue("page",Cursor(query:digest,next:token)))
        }
        return .object(result)
    }

    // Only a person can poll this inbox summary. Rebuild exactly that
    // projection after expiry. Never persist mailbox content or an index.
    func history() async throws -> CJ {
        var baseline: String?, rebuilt = false, changed = Set<String>()
        if let raw = input["cursor"] {
            guard let value = raw.stringValue else { throw ComponentAdapterError.invalid }
            if !value.isEmpty { baseline = try resolve("history",value) }
        }
        if let start = baseline {
            var next: String?, seen = Set<String>()
            repeat {
                var args = [URLQueryItem(name:"startHistoryId",value:start),.init(name:"maxResults",value:"100"),
                            .init(name:"fields",value:"history(id,messages(id)),nextPageToken,historyId")]
                if let next { args.append(.init(name:"pageToken",value:next)) }
                try await GmailBackoff.shared.check(account.generation)
                let response = try await checked(session.send(.get,path:["history"],query:args,limit:256 << 10))
                if response.status == 404 {
                    baseline = nil
                    changed.removeAll()
                    break
                }
                let body = try GmailOAuth.json(response)
                guard let rows = (body["history"] ?? .array([])).arrayValue, rows.count <= 100 else {
                    throw ComponentAdapterError.invalid
                }
                for row in rows {
                    guard let messages = row["messages"]?.arrayValue else { throw ComponentAdapterError.invalid }
                    for item in messages { changed.insert(try Self.remote(item)) }
                    guard changed.count <= 4096 else { throw ComponentAdapterError.limit }
                }
                next = try body["nextPageToken"].map { _ in try body.field("nextPageToken") }
                if let next {
                    guard seen.insert(next).inserted, seen.count < 32, (1...2048).contains(next.utf8.count)
                    else { throw ComponentAdapterError.limit }
                } else {
                    let end = try body.field("historyId")
                    guard let first = UInt64(start), let last = UInt64(end), last >= first else {
                        throw ComponentAdapterError.conflict
                    }
                    baseline = end
                }
            } while next != nil
        }
        if baseline == nil {
            let profile = try await get(["profile"],[.init(name:"fields",value:"historyId")])
            baseline = try profile.field("historyId")
            rebuilt = true
        }
        let inbox = try await get(["labels","INBOX"])
        guard let baseline, UInt64(baseline) != nil, inbox["id"] == .string("INBOX"),
              let unread = inbox["messagesUnread"]?.intValue, unread >= 0 else { throw ComponentAdapterError.invalid }
        return try .object(["status":.string(changed.isEmpty ? "empty" : "ok"),"rebuilt":.bool(rebuilt),
                            "cursor":.string(issue("history",baseline)),"changed":.int(changed.count),"unread":.int(unread)])
    }
}
