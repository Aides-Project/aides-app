import AidesCore
import Foundation

extension FastmailReader {
    static let draftFields = revision + MailCompose.headers + [
        "subject","textBody","htmlBody","bodyValues","attachments","inReplyTo","references","sender","blobId"
    ]

    func draftKey(_ id: String) throws -> String {
        let account = try session.principal()
        return try TaskBasis.fingerprint([account.workspace.uuidString,account.origin,account.subject,id])
    }

    func draftFolder(_ boxes: [CJ], sending: Bool = false) throws -> String {
        let id = try role("drafts",in:boxes)
        let right = sending ? "mayRemoveItems" : "mayAddItems"
        guard boxes.first(where:{ $0["id"] == .string(id) })?["myRights"]?[right] == .bool(true) else {
            throw ComponentAdapterError.denied
        }
        return id
    }

    func requireDraft(_ item: CJ, folder: String) throws {
        guard item["keywords"]?["$draft"] == .bool(true),
              item["mailboxIds"] == .object([folder:.bool(true)]) else { throw ComponentAdapterError.conflict }
    }

    func readDraft(_ id: String, folder: String, version: CJ? = nil) async throws -> CJ {
        // A draft grant is not a body grant for arbitrary Inbox rows.
        let meta = try await client.get(.email,ids:[id],properties:Self.revision)
        guard let row = meta["list"]?.list.first else { throw ComponentAdapterError.conflict }
        try requireDraft(row,folder:folder)
        let pin = try refs.version(row)
        guard version == nil || version == .string(pin) else { throw ComponentAdapterError.conflict }
        let page = try await client.get(.email,ids:[id],properties:Self.draftFields,bodyBytes:16384)
        guard let item = page["list"]?.list.first, try refs.version(item) == pin else { throw ComponentAdapterError.conflict }
        return item
    }

    /// Only reopen an unambiguous, single plain-text representation. A
    /// hidden alternative must never be dispatched behind the reviewed text.
    func unpack(_ row: CJ, source: MailOrigin?) async throws -> MailCompose {
        guard let parts = row["textBody"]?.arrayValue, parts.count == 1,
              parts[0]["type"] == .string("text/plain"), let key = parts[0]["partId"]?.stringValue,
              let body = row["bodyValues"]?[key], let text = body["value"]?.stringValue,
              body["isEncodingProblem"] == .bool(false), body["isTruncated"] == .bool(false),
              row["htmlBody"]?.arrayValue == [], row["sender"] == nil || row["sender"] == .null,
              let files = row["attachments"]?.arrayValue, files.count <= 5,
              let subject = row["subject"]?.stringValue else { throw ComponentAdapterError.invalid }
        var fields = [String:CJ]()
        for key in MailCompose.headers {
            fields[key] = .string(try Self.addresses(row,key).joined(separator:", "))
        }
        fields["subject"] = .string(subject)
        fields["body"] = .string(text.replacingOccurrences(of:"\r\n",with:"\n"))
        fields["source"] = .string("")
        fields["sourceTitle"] = .string("")
        if let source {
            let (template,headers) = try await original(source,from:fields["from"]?.text ?? "")
            for key in ["inReplyTo","references"] {
                guard (row[key] ?? .null) == (headers[key] ?? .null) else { throw ComponentAdapterError.conflict }
            }
            fields["source"] = template.json["source"]
            fields["sourceTitle"] = template.json["sourceTitle"]
        }
        var attachments = [String]()
        for file in files {
            guard client.scopes.contains("mail.attachment"), let size = file["size"]?.intValue,
                  (0...(8 << 20)).contains(size), file["type"] == .string("application/octet-stream"),
                  file["disposition"] == .string("attachment") else { throw ComponentAdapterError.denied }
            let name = try ContentPartBudget.attachmentName(file.field("name"))
            let blob = try file.field("blobId")
            let bytes = try await client.download(blobID:blob, limit:max(1,size))
            guard bytes.count == size else { throw ComponentAdapterError.conflict }
            let pin = MailAttachment(blob:blob,name:name,size:size,digest:ComponentAdapterHost.digest(bytes))
            attachments.append(try refs.encode("attachment",pin))
        }
        fields["attachments"] = .string(attachments.joined(separator:","))
        return try MailCompose(.object(fields))
    }

    func output(_ row: CJ, _ mail: MailCompose, status: String) throws -> CJ {
        var fields = mail.json
        fields["id"] = .string(try refs.issue("email",row.field("id")))
        fields["version"] = .string(try refs.version(row))
        fields["status"] = .string(status)
        return .object(fields)
    }

    func saveDraft() async throws -> CJ {
        let mail = try MailCompose(input)
        let folder = try await draftFolder(mailboxes())
        var email: [String:CJ] = [
            "mailboxIds":.object([folder:.bool(true)]), "keywords":.object(["$draft":.bool(true),"$seen":.bool(true)]),
            "subject":input["subject"] ?? .string(""),
            "textBody":.array([.object(["partId":.string("body"),"type":.string("text/plain")])]),
            "bodyValues":.object(["body":.object(["value":input["body"] ?? .string("")])])
        ]
        for (key,addresses) in mail.recipients where !addresses.isEmpty {
            email[key] = .array(addresses.map { .object(["email":.string($0)]) })
        }
        let origin: MailOrigin?
        if let token = mail.fields["source"], !token.isEmpty {
            let pin: MailOrigin = try refs.decode("original",token)
            let (template,headers) = try await original(pin,from:input.field("from"))
            guard template.json["sourceTitle"] == input["sourceTitle"] else { throw ComponentAdapterError.conflict }
            email.merge(headers) { _, new in new }
            origin = pin
        } else { origin = nil }
        var files = [CJ]()
        for token in mail.attachments {
            let pin: MailAttachment = try refs.decode("attachment",token)
            try await checkAttachment(pin)
            files.append(.object(["blobId":.string(pin.blob),"name":.string(pin.name),
                                  "type":.string("application/octet-stream"),"disposition":.string("attachment")]))
        }
        if !files.isEmpty { email["attachments"] = .array(files) }
        let state = try await client.get(.email,ids:[],properties:["id"]).field("state")
        let result = try await client.createDraft(state:state,email:email)
        guard let id = result["created"]?["draft"]?["id"]?.stringValue else { throw ComponentAdapterError.unknown }
        let draft = try await readDraft(id,folder:folder)
        let confirmed = try await unpack(draft,source:origin)
        guard try TaskBasis.fingerprint(confirmed.fields) == TaskBasis.fingerprint(mail.fields) else {
            throw ComponentAdapterError.unknown
        }
        let key = try draftKey(id)
        let record = try MailStorage.Remote(scope:MailStorage.scope(session),origin:origin,digest:TaskBasis.fingerprint(draft))
        try await session.request.store.update { state in
            var storage = state.components.mail ?? MailStorage()
            guard storage.remote.count < 50000, storage.remote[key] == nil else { throw ComponentAdapterError.conflict }
            storage.remote[key] = record
            state.components.mail = storage
        }
        return try output(draft,confirmed,status:"verified")
    }

    func reopen() async throws -> CJ {
        let id = try refs.resolve("email",input.field("id"))
        let draft = try await readDraft(id,folder:draftFolder(mailboxes()),version:input["version"])
        let key = try draftKey(id)
        let record = await session.request.store.snapshot().components.mail?.remote[key]
        if let record {
            guard try record.scope == MailStorage.scope(session), try record.digest == TaskBasis.fingerprint(draft) else {
                throw ComponentAdapterError.conflict
            }
        }
        let mail = try await unpack(draft,source:record?.origin)
        return try output(draft,mail,status:"ok")
    }
}
