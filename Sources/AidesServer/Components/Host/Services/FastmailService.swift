import AidesCore
import Foundation

enum FastmailService: ServiceAdapter {
    static func route(_ name: String, _ scopes: Set<String>, _ inputs: Set<String>,
                      action: String = "read", callers: Set<String> = ["view"]) -> ServiceRoute {
        .init(profile: "fastmail", operation: name, action: action, origin: JMAPSession.origin,
              endpoint: .specialized, methods: ["oauth"], scopes: scopes, callers: callers,
              inputs: inputs, requiresResource: false)
    }

    static let routes: [ServiceRoute] = [
        route("folders", ["mail.list"], []),
        route("inbox", ["mail.list"], ["folder","keyword","sender","after","before","unread","cursor"]),
        route("thread", ["mail.list"], ["id","version"]),
        route("open", ["mail.body"], ["id","version"]),
        route("find", ["mail.list","mail.agent"], ["folder","keyword","sender","after","before","unread","cursor"], callers:["agent"]),
        route("extract", ["mail.body","mail.agent"], ["id","version"], callers:["agent"]),
        route("change", ["mail.organize"], ["id","version","change","destination"], action: "update", callers:["view","agent"]),
        route("trash", ["mail.trash"], ["id","version"], action: "update", callers:["view","agent"]),
        route("folderrename", ["mail.folderRename"], ["id","version","name"], action: "update"),
        route("folderdelete", ["mail.folderDelete"], ["id","version"], action: "delete"),
        route("refresh", ["mail.sync","mail.list"], [], action: "refresh", callers: ["automation"]),
        route("snapshot", ["mail.sync","mail.list"], [], callers: ["widget"])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        guard session.request.selector == nil,
              try session.principal().declaration == "fastmail" else { throw ComponentAdapterError.denied }
        do {
            if session.route.operation == "snapshot" { return try await FastmailReader.snapshot(session) }
            let reader = try await FastmailReader(session: session, refs: FastmailReferences(session),
                                                  client: JMAPClient.open(session))
            switch session.route.operation {
            case "refresh": return try await reader.refresh()
            case "folders": return try await reader.folders()
            case "inbox", "find": return try await reader.inbox()
            case "extract": return try await reader.extract()
            case "thread": return try await reader.thread()
            case "open": return try await reader.open()
            case "change", "trash": return try await reader.organize()
            case "folderrename", "folderdelete": return try await reader.manageMailbox()
            default: throw ComponentAdapterError.denied
            }
        } catch JMAPError.rateLimited(let retry) {
            if session.possibleMutation { throw ComponentAdapterError.unknown }
            if session.route.action == "refresh" { throw SyncFailure.rateLimited(seconds: retry ?? 60) }
            var output: [String:CJ] = ["status":.string("rateLimited")]
            if ["inbox","folders","thread","find"].contains(session.route.operation) { output["items"] = .array([]) }
            if let retry { output["retryAfter"] = .int(retry) }
            return .object(output)
        }
    }
}

struct FastmailReader: Sendable {
    let session: ServiceSession
    let refs: FastmailReferences
    let client: JMAPClient
    var input: CJ { session.request.input }
    static let revision = ["id","threadId","keywords","mailboxIds"]
    static let headers = revision + ["subject","from","receivedAt"]

    static func display(_ text: String?, limit: Int = 512) -> String {
        guard let text else { return "" }
        let limited = String(text.unicodeScalars.prefix(limit))
        if ComponentContentText.safe(limited, multiline: false) { return limited }
        return limited.unicodeScalars.map {
            ComponentContentText.safe(String($0), multiline: false) ? String($0) : " "
        }.joined()
    }

    func directory() async throws -> ([CJ], String) {
        let result = try await client.get(.mailbox, ids: nil,
            properties: ["id","name","role","unreadEmails","myRights","parentId","totalEmails"])
        let rows = result["list"]?.list ?? []
        guard rows.count <= 500 else { throw ComponentAdapterError.limit }
        return (rows, try result.field("state"))
    }

    func mailboxes() async throws -> [CJ] { try await directory().0 }

    func role(_ name: String, in boxes: [CJ]) throws -> String {
        let matches = boxes.filter { $0["role"] == .string(name) }
        guard matches.count == 1, let id = matches.first?["id"]?.stringValue else {
            throw ComponentAdapterError.unavailable
        }
        return id
    }

    func folders() async throws -> CJ {
        let (boxes, state) = try await directory()
        let items = try boxes.map { box -> CJ in
            let name = Self.display(try box.field("name"), limit: 1024)
            var item: [String:CJ] = ["id": .string(try refs.issue("mailbox", box.field("id"))),
                                     "name": .string(name), "kind": .string("folder")]
            item["version"] = .string(try folderVersion(box, state))
            if let role = box["role"]?.stringValue { item["role"] = .string(Self.display(role, limit: 128)) }
            if let count = box["unreadEmails"]?.intValue, count >= 0 { item["unread"] = .int(count) }
            return .object(item)
        }
        return .object(["status":.string(items.isEmpty ? "empty" : "ok"), "items":.array(items)])
    }

    private func filter(_ boxes: [CJ]) throws -> [String:CJ] {
        var filter = [String:CJ]()
        for (key, value) in input.objectValue ?? [:] {
            if key == "unread" {
                guard let unread = value.boolValue else { throw ComponentAdapterError.invalid }
                if unread { filter["notKeyword"] = .string("$seen") }
                continue
            }
            guard let text = value.stringValue else { throw ComponentAdapterError.invalid }
            if text.isEmpty { continue }
            switch key {
            case "folder":
                let id = try refs.resolve("mailbox", text)
                guard boxes.contains(where: { $0["id"] == .string(id) }) else { throw ComponentAdapterError.conflict }
                filter["inMailbox"] = .string(id)
            case "keyword", "sender":
                guard ComponentContentText.safe(text, multiline: false) else { throw ComponentAdapterError.invalid }
                filter[key == "sender" ? "from" : "text"] = value
            case "after", "before":
                let utc = text + "T00:00:00Z"
                let parser = ISO8601DateFormatter()
                guard let date = parser.date(from: utc), parser.string(from: date) == utc else {
                    throw ComponentAdapterError.invalid
                }
                filter[key] = .string(utc)
            case "cursor": break
            default: throw ComponentAdapterError.invalid
            }
        }
        if let start = filter["after"]?.stringValue, let end = filter["before"]?.stringValue, start >= end {
            throw ComponentAdapterError.invalid
        }
        if filter["inMailbox"] == nil { filter["inMailbox"] = .string(try role("inbox", in: boxes)) }
        return filter
    }

    func inbox() async throws -> CJ {
        let boxes = try await mailboxes()
        let filter = try filter(boxes)
        let kind = "cursor-" + (try TaskBasis.fingerprint(filter))
        var position = 0, previous: String?
        if let cursor = input["cursor"]?.stringValue, !cursor.isEmpty {
            let parts = try refs.resolve(kind, cursor).split(separator: ".")
            guard parts.count == 2, let number = Int(parts[0]), number > 0 else { throw ComponentAdapterError.invalid }
            position = number
            previous = String(parts[1])
        }
        let limit = min(client.service.limits["maxObjectsInGet"]?.intValue ?? 50, session.request.caller == "agent" ? 5 : 50)
        guard limit > 0 else { throw ComponentAdapterError.limit }
        let result = try await client.query(filter: filter, position: position, limit: limit + 1)
        let state = try TaskBasis.fingerprint(result.field("queryState"))
        guard previous == nil || state == previous else { throw ComponentAdapterError.conflict }
        let ids = result["ids"]?.strings ?? []
        let next = ids.count > limit ? try refs.issue(kind, "\(position + limit).\(state)") : nil
        return try await messages(Array(ids.prefix(limit)), boxes: boxes, next: next, folder: filter["inMailbox"]?.text)
    }

    func selected(_ fields: [String] = revision, bytes: Int? = nil) async throws -> (CJ, String) {
        let id = try refs.resolve("email", input.field("id"))
        let get = try await client.get(.email, ids: [id], properties: fields, bodyBytes: bytes)
        guard let item = get["list"]?.list.first, try input["version"] == .string(refs.version(item))
        else { throw ComponentAdapterError.conflict }
        return (item, try get.field("state"))
    }

    func thread() async throws -> CJ {
        let (selected, _) = try await selected()
        let id = try selected.field("threadId")
        let result = try await client.get(.thread, ids: [id], properties: ["id","emailIds"])
        guard let list = result["list"]?.list.first?["emailIds"]?.arrayValue else { throw ComponentAdapterError.conflict }
        let ids = list.compactMap(\.stringValue)
        guard ids.count == list.count, Set(ids).count == ids.count,
              let index = try ids.firstIndex(of: selected.field("id")) else { throw ComponentAdapterError.conflict }
        let count = min(50, client.service.limits["maxObjectsInGet"]?.intValue ?? 50)
        guard count > 0 else { throw ComponentAdapterError.limit }
        let start = max(0, min(ids.count - count, index - count / 2))
        return try await messages(Array(ids.dropFirst(start).prefix(count)), boxes: mailboxes(),
                                  thread: id, partial: ids.count > count)
    }

    func names(_ item: CJ, boxes: [CJ]) throws -> String {
        let ids = item["mailboxIds"]?.objectValue ?? [:]
        let matching = boxes.filter { ids[$0["id"]?.text ?? ""] == .bool(true) }
        guard !ids.isEmpty, matching.count == ids.count else { throw ComponentAdapterError.conflict }
        return Self.display(matching.compactMap { $0["name"]?.stringValue }.joined(separator: ", "), limit: 4096)
    }

    private func messages(_ ids: [String], boxes: [CJ], next: String? = nil, folder: String? = nil,
                          thread: String? = nil, partial: Bool = false) async throws -> CJ {
        if ids.isEmpty { return .object(["status":.string("empty"), "items":.array([])]) }
        let page = try await client.get(.email, ids: ids, properties: Self.headers)
        let account = try session.principal()
        let parser = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var items = [CJ]()
        for id in ids {
            guard let item = page["list"]?.list.first(where: { $0["id"] == .string(id) }) else { continue }
            let threadID = try item.field("threadId")
            guard JMAPSession.validID(threadID), thread == nil || threadID == thread,
                  folder.map({ item["mailboxIds"]?[$0] == .bool(true) }) ?? true else {
                throw ComponentAdapterError.conflict
            }
            let from = item["from"]?.list.first
            let date = try item.field("receivedAt")
            guard date.utf8.count <= 64, date.hasSuffix("Z"),
                  parser.date(from: date) != nil || fractional.date(from: date) != nil else {
                throw ComponentAdapterError.invalid
            }
            let version = try refs.version(item)
            if thread != nil, input["id"] == .string(try refs.issue("email", id)),
               input["version"] != .string(version) { throw ComponentAdapterError.conflict }
            let message = CJ.object([
                "id":.string(try refs.issue("email", id)), "version":.string(version),
                "thread":.string(try refs.issue("thread", threadID)), "account":.string(Self.display(account.name)),
                "subject":.string(Self.display(item["subject"]?.stringValue, limit: 2048)),
                "sender":.string(Self.display(from?["email"]?.stringValue ?? from?["name"]?.stringValue, limit: 1024)),
                "date":.string(date), "folder":.string(try names(item, boxes: boxes)),
                "unread":.bool(item["keywords"]?["$seen"] == nil), "starred":.bool(item["keywords"]?["$flagged"] != nil)
            ])
            try WorkspaceMailIndex.current?.record(row: message, object: id, revision: TaskBasis.fingerprint([
                item["threadId"], item["keywords"], item["mailboxIds"]
            ]))
            items.append(message)
        }
        var result: [String:CJ] = ["status":.string(partial || items.count != ids.count ? "partial" : "ok"),
                                  "items":.array(items)]
        if let next {
            if session.request.caller == "agent" { result["status"] = .string("partial") }
            else { result["next"] = .string(next) }
        }
        return .object(result)
    }
}
