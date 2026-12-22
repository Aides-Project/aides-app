import AidesCore
import Foundation

extension GmailMail {
    struct Draft {
        let container: String
        let row: CJ
        let mime: GmailMIME
        let digest: String
        let key: String
        let source: MailOrigin?
    }

    func draftKey(_ id: String) throws -> String {
        try TaskBasis.fingerprint(["Gmail draft",account.workspace.uuidString,account.subject,id])
    }

    func saveDraft() async throws -> CJ {
        let letter = try MailCompose(input), from = try input.field("from")
        guard try await identity().address == from else { throw ComponentAdapterError.conflict }
        var pin: MailOrigin?, reply: String?
        if let token = letter.fields["source"], !token.isEmpty {
            let source: MailOrigin = try resolve("original",token)
            let original = try await origin(source,from:from)
            guard original.mail.json["sourceTitle"] == input["sourceTitle"] else { throw ComponentAdapterError.conflict }
            pin = source
            reply = original.reply
        }
        let bytes = try await GmailMIME.generate(letter,files:upload(letter),reply:reply)
        let args: CJ = .object(["message":.object(["raw":.string(GmailMIME.encode(bytes))])])
        let result = try await session.send(.post(args),path:["drafts"])
        let created = try GmailOAuth.json(result)
        let container = try Self.remote(created)
        let draft = try await fetch(container,expected:bytes,origin:pin)
        guard created["message"]?["id"] == draft.row["id"] else { throw ComponentAdapterError.unknown }
        let output = try await draftOutput(draft,status:"verified")
        let record = MailStorage.Remote(scope:scope,origin:pin,digest:draft.digest)
        try await session.check()
        try await session.request.store.update { state in
            var storage = state.components.mail ?? MailStorage()
            guard storage.remote.count < 50000, storage.remote[draft.key] == nil,
                  state.components.receipts[session.request.id]?["status"] == .string("dispatching"),
                  state.components.connections[account.id] == (try CJ.encoding(account))
            else { throw ComponentAdapterError.conflict }
            storage.remote[draft.key] = record
            state.components.mail = storage
        }
        return output
    }

    func fetch(_ container: String, expected: Data? = nil, origin: MailOrigin? = nil) async throws -> Draft {
        let key = try draftKey(container)
        let record = await session.request.store.snapshot().components.mail?.remote[key]
        guard expected != nil || record?.scope == scope else { throw ComponentAdapterError.denied }
        let body = try await get(["drafts",container],[.init(name:"format",value:"raw")],limit:5 << 20)
        guard body["id"] == .string(container), let row = body["message"], try Self.labels(row) == ["DRAFT"]
        else { throw ComponentAdapterError.conflict }
        let bytes = try Self.decode(row.field("raw"),limit:3 << 20)
        let digest = try TaskBasis.fingerprint([container,Self.remote(row),Self.remote(row,"threadId"),
                                               Self.remote(row,"historyId"),ComponentAdapterHost.digest(bytes)])
        if let expected {
            guard bytes == expected else { throw ComponentAdapterError.conflict }
        } else if digest != record?.digest { throw ComponentAdapterError.conflict }
        let mime = try GmailMIME(bytes)
        guard mime.files.isEmpty || session.route.scopes.contains("mail.attachment") else {
            throw ComponentAdapterError.denied
        }
        return Draft(container:container,row:row,mime:mime,digest:digest,key:key,source:origin ?? record?.origin)
    }

    // Gmail folder rows contain only message IDs. Resolve a container using
    // a bounded ID-only list, never an arbitrary draft supplied by a page.
    func container(_ id: String) async throws -> String {
        var seen = Set<String>(), next: String?
        repeat {
            var query = [URLQueryItem(name:"fields",value:"drafts(id,message(id)),nextPageToken"),
                         .init(name:"maxResults",value:"100")]
            if let next { query.append(.init(name:"pageToken",value:next)) }
            let response = try await get(["drafts"],query)
            guard let rows = (response["drafts"] ?? .array([])).arrayValue, rows.count <= 100
            else { throw ComponentAdapterError.invalid }
            if let row = rows.first(where:{ $0["message"]?["id"] == .string(id) }) {
                return try Self.remote(row)
            }
            next = try response["nextPageToken"].map { _ in try response.field("nextPageToken") }
            if let next {
                guard seen.insert(next).inserted, seen.count < 10 else { throw ComponentAdapterError.limit }
            }
        } while next != nil
        throw ComponentAdapterError.conflict
    }

    func readDraft() async throws -> Draft {
        let token = try input.field("id")
        let draft: Draft
        if let id: String = try? resolve("draft",token) { draft = try await fetch(id) }
        else {
            let id: String = try resolve("message",token)
            draft = try await fetch(container(id))
            guard draft.row["id"] == .string(id) else { throw ComponentAdapterError.conflict }
        }
        guard try version(draft.row) == input.field("version") else { throw ComponentAdapterError.conflict }
        return draft
    }

    func draftOutput(_ draft: Draft, status: String) async throws -> CJ {
        var fields = draft.mime.fields
        fields["source"] = .string("")
        fields["sourceTitle"] = .string("")
        if let pin = draft.source {
            let original = try await origin(pin,from:fields["from"]?.text ?? "")
            guard original.reply == draft.mime.reply else { throw ComponentAdapterError.conflict }
            fields["source"] = original.mail.json["source"]
            fields["sourceTitle"] = original.mail.json["sourceTitle"]
        }
        fields["attachments"] = .string(try draft.mime.files.enumerated().map { index,item in
            let file = MailAttachment(blob:String(index),name:item.0,size:item.1.count,digest:ComponentAdapterHost.digest(item.1))
            return try issue("attachment",GmailAttachment(file:file,message:draft.container,revision:draft.digest))
        }.joined(separator:","))
        var result = try MailCompose(.object(fields)).json
        result["id"] = .string(try issue("draft",draft.container))
        result["version"] = .string(try version(draft.row))
        result["status"] = .string(status)
        return .object(result)
    }
}
