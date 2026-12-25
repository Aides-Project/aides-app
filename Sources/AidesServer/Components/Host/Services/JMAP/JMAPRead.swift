import AidesCore
import Foundation

extension JMAPClient {
    private static let mailScopes: Set<String> = [
        "mail.list", "mail.body", "mail.organize", "mail.trash", "mail.attachment", "mail.draft", "mail.send"
    ]

    private func allowedProperties(_ kind: JMAPKind) -> Set<String> {
        switch kind {
        case .mailbox:
            return ["id","name","parentId","role","sortOrder","totalEmails","unreadEmails","totalThreads",
                    "unreadThreads","myRights","isSubscribed"]
        case .thread: return ["id","emailIds"]
        case .identity: return ["id","name","email","replyTo","bcc","mayDelete"]
        case .emailSubmission: return ["id","identityId","emailId","threadId","sendAt","undoStatus","deliveryStatus"]
        case .email:
            var fields: Set<String> = ["id","threadId","mailboxIds","keywords","size","receivedAt","from","to",
                                       "sender","cc","replyTo","subject","sentAt","hasAttachment","messageId",
                                       "inReplyTo","references"]
            if !scopes.isDisjoint(with: ["mail.body","mail.draft","mail.send","mail.attachment"]) {
                fields.formUnion(["attachments","blobId","bodyStructure"])
            }
            if !scopes.isDisjoint(with: ["mail.body","mail.draft","mail.send"]) {
                fields.formUnion(["textBody","htmlBody","bodyValues","preview","bcc"])
            }
            return fields
        }
    }

    private func getArguments(_ kind: JMAPKind, ids: [String]?, properties: [String], bodyBytes: Int?) throws -> [String:CJ] {
        guard properties.contains("id"), Set(properties).count == properties.count,
              allowedProperties(kind).isSuperset(of: properties)
        else { throw ComponentAdapterError.denied }
        var args: [String:CJ] = ["properties": .array(properties.map(CJ.string))]
        if let ids {
            guard ids.count <= min(service.limits["maxObjectsInGet"]?.intValue ?? 256, 256),
                  ids.allSatisfy(JMAPSession.validID), Set(ids).count == ids.count else { throw ComponentAdapterError.invalid }
            args["ids"] = .array(ids.map(CJ.string))
        } else if kind != .mailbox && kind != .identity { throw ComponentAdapterError.denied }
        if kind == .email && !Set(properties).isDisjoint(with: ["bodyStructure","attachments","textBody","htmlBody"]) {
            let parts = ["partId","blobId","size","name","type","charset","disposition","cid","subParts"]
            args["bodyProperties"] = .array(parts.map(CJ.string))
        }
        if let bodyBytes {
            guard kind == .email, properties.contains("bodyValues"), (1...524288).contains(bodyBytes),
                  ids?.count == 1 else { throw ComponentAdapterError.denied }
            args["fetchTextBodyValues"] = .bool(true)
            args["fetchHTMLBodyValues"] = .bool(true)
            args["maxBodyValueBytes"] = .number(Double(bodyBytes))
        }
        return args
    }

    func get(_ kind: JMAPKind, ids: [String]?, properties: [String], bodyBytes: Int? = nil) async throws -> CJ {
        let args = try getArguments(kind, ids: ids, properties: properties, bodyBytes: bodyBytes)
        let page = try await read(kind, calls: [(.get, args)])[0]
        return try validateGet(page, ids: ids, properties: properties)
    }

    private func validateGet(_ page: CJ, ids: [String]?, properties: [String]) throws -> CJ {
        guard Self.state(page["state"]), let list = page["list"]?.arrayValue, list.count <= 4096
        else { throw ComponentAdapterError.invalid }
        var found = Set<String>()
        let fields = Set(properties)
        let projected = try list.map { row -> CJ in
            guard let id = row["id"]?.stringValue, JMAPSession.validID(id), found.insert(id).inserted,
                  let object = row.objectValue else { throw ComponentAdapterError.invalid }
            return .object(object.filter { fields.contains($0.key) })
        }
        if let missing = page["notFound"], missing != .null {
            let absent = try Self.ids(missing)
            guard ids != nil || absent.isEmpty else { throw ComponentAdapterError.invalid }
            for id in absent where !found.insert(id).inserted { throw ComponentAdapterError.invalid }
        }
        guard var result = page.objectValue, ids == nil || found == Set(ids ?? []) else { throw ComponentAdapterError.invalid }
        result["list"] = .array(projected)
        return .object(result)
    }

    private func queryArguments(filter: [String:CJ], position: Int, limit: Int) throws -> [String:CJ] {
        guard !scopes.isDisjoint(with: ["mail.list","mail.draft","mail.send"]) else {
            throw ComponentAdapterError.denied
        }
        guard (0...1_000_000).contains(position), (1...100).contains(limit) else { throw ComponentAdapterError.limit }
        for (key, item) in filter {
            guard let value = item.stringValue, (1...1024).contains(value.utf8.count),
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { throw ComponentAdapterError.invalid }
            switch key {
            case "inMailbox" where JMAPSession.validID(value): break
            case "text", "from": break
            case "after", "before":
                guard value.hasSuffix("Z"), ISO8601DateFormatter().date(from: value) != nil else {
                    throw ComponentAdapterError.invalid
                }
            case "notKeyword", "hasKeyword":
                guard ["$seen","$flagged","$draft"].contains(value) else { throw ComponentAdapterError.denied }
            default: throw ComponentAdapterError.denied
            }
        }
        return ["position": .number(Double(position)), "limit": .number(Double(limit)), "filter": .object(filter),
                "sort": .array([.object(["property": .string("receivedAt"), "isAscending": .bool(false)])])]
    }

    func query(filter: [String:CJ], position: Int, limit: Int) async throws -> CJ {
        let args = try queryArguments(filter: filter, position: position, limit: limit)
        let result = try await read(.email, calls: [(.query, args)])[0]
        _ = try queryIDs(result, position: position, limit: limit)
        return result
    }

    /// The only allowed result reference. Both calls are constructed here,
    /// in order, for the same account. No caller can supply a reference path.
    func queryAndGet(filter: [String:CJ], position: Int, limit: Int, properties: [String]) async throws -> (CJ,CJ) {
        let query = try queryArguments(filter: filter, position: position, limit: limit)
        guard limit <= service.limits["maxObjectsInGet"]?.intValue ?? 100 else { throw ComponentAdapterError.limit }
        var get = try getArguments(.email, ids: [], properties: properties, bodyBytes: nil)
        get["ids"] = nil
        get["#ids"] = .object(["resultOf":.string("c0"), "name":.string("Email/query"), "path":.string("/ids")])
        let result = try await read(.email, calls: [(.query,query),(.get,get)])
        let ids = try queryIDs(result[0], position: position, limit: limit)
        return try (result[0], validateGet(result[1], ids: ids, properties: properties))
    }

    private func queryIDs(_ result: CJ, position: Int, limit: Int) throws -> [String] {
        let ids = try Self.ids(result["ids"])
        guard Self.state(result["queryState"]), result["position"]?.intValue == position, ids.count <= limit
        else { throw ComponentAdapterError.invalid }
        return ids
    }

    func changes(_ kind: JMAPKind, since: String, maxChanges: Int = 100) async throws -> CJ {
        guard kind != .identity, Self.state(.string(since)), (1...500).contains(maxChanges)
        else { throw ComponentAdapterError.invalid }
        let args: [String:CJ] = ["sinceState": .string(since), "maxChanges": .number(Double(maxChanges))]
        let result = try await read(kind, calls: [(.changes, args)])[0]
        guard result["oldState"] == .string(since), Self.state(result["newState"]),
              let more = result["hasMoreChanges"]?.boolValue, !more || result["newState"] != .string(since)
        else { throw ComponentAdapterError.invalid }
        let all = try ["created","updated","destroyed"].flatMap { try Self.ids(result[$0]) }
        guard all.count <= maxChanges, all.count == Set(all).count else { throw ComponentAdapterError.invalid }
        return result
    }

    func changePages(_ kind: JMAPKind, since: String, maxChanges: Int = 100) async throws -> [CJ] {
        var pages = ServicePagination(initial: service.api, maxPages: 21)
        var cursor = since, result = [CJ]()
        while true {
            try pages.advance(cursor: cursor)
            let page = try await changes(kind, since: cursor, maxChanges: maxChanges)
            result.append(page)
            guard page["hasMoreChanges"] == .bool(true), let next = page["newState"]?.stringValue else { return result }
            cursor = next
        }
    }

    private static func ids(_ raw: CJ?) throws -> [String] {
        guard let values = raw?.arrayValue else { throw ComponentAdapterError.invalid }
        let ids = values.compactMap(\.stringValue)
        guard ids.count == values.count, Set(ids).count == ids.count, ids.allSatisfy(JMAPSession.validID)
        else { throw ComponentAdapterError.invalid }
        return ids
    }

    static func state(_ value: CJ?) -> Bool {
        guard let raw = value?.stringValue else { return false }
        return (1...4096).contains(raw.utf8.count) && raw.utf8.allSatisfy { (32...126).contains($0) }
    }

    private enum Read: String { case query, get, changes }

    private func read(_ kind: JMAPKind, calls: [(Read,[String:CJ])]) async throws -> [CJ] {
        let folders = kind == .mailbox && !scopes.isDisjoint(with: ["mail.folderDelete", "mail.folderRename"])
        guard folders || !scopes.isDisjoint(with: Self.mailScopes),
              !kind.submission || (service.canSubmit && scopes.contains("mail.send")),
              calls.count <= service.limits["maxCallsInRequest"]?.intValue ?? 2
        else { throw ComponentAdapterError.denied }
        let methods = calls.enumerated().map { index, call -> CJ in
            var args = call.1
            args["accountId"] = .string(service.accountID)
            return .array([.string(kind.rawValue + "/" + call.0.rawValue), .object(args), .string("c\(index)")])
        }
        let data = try envelope(methods, submission: kind.submission)
        let response = try await transport.send(service.endpoint, url: service.api, method: "POST",
            headers: ["Authorization": authorization(), "Content-Type": "application/json"], body: data, limit: 4 << 20,
            beforeWrite: check)
        try await check()
        guard let results = try JMAPSession.json(response)["methodResponses"]?.arrayValue,
              results.count == calls.count else { throw ComponentAdapterError.invalid }
        return try zip(methods, results).map { method, result in
            guard let row = result.arrayValue, row.count == 3, row[2] == method.arrayValue?[2]
            else { throw ComponentAdapterError.invalid }
            if row[0] == .string("error") {
                switch row[1]["type"] {
                case .string("cannotCalculateChanges"): throw JMAPError.cannotCalculateChanges
                case .string("rateLimit"): throw JMAPError.rateLimited(nil)
                default: throw JMAPError.rejected
                }
            }
            guard row[0] == method.arrayValue?[0], row[1]["accountId"] == .string(service.accountID)
            else { throw ComponentAdapterError.invalid }
            return row[1]
        }
    }

    func envelope(_ methods: [CJ], submission: Bool) throws -> Data {
        var using = [JMAPSession.core, JMAPSession.mail]
        if submission { using.append(JMAPSession.submission) }
        let data = try JSONEncoder().encode(CJ.object(["using": .array(using.map(CJ.string)), "methodCalls": .array(methods)]))
        guard data.count <= min(service.limits["maxSizeRequest"]?.intValue ?? (2 << 20), 2 << 20)
        else { throw ComponentAdapterError.limit }
        return data
    }
}
