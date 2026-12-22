import AidesCore
import Foundation

extension OutlookService {
    static let composeRoutes: [ServiceRoute] = [
        route("localdraft",["mail.draft"],MailCompose.keys.union(["local","revision"]),action:"create"),
        route("localdrafts",["mail.draft"],[]),
        route("localopen",["mail.draft"],["local","revision"]),
        route("identities",["mail.send"],[]),
        route("compose",["mail.body"],["id","version","mode","from"]),
        route("attach",["mail.attachment"],["resource","handle","name","digest"],action:"create"),
        route("draft",["mail.draft"],MailCompose.keys,action:"create"),
        route("reopen",["mail.draft"],["id","version"]),
        route("send",["mail.send","mail.draft"],MailCompose.keys.union(["identity","id","version"]),action:"send"),
        route("reconcile",["mail.send","mail.draft"],["operation"])
    ].map { initial in
        var item = initial
        item.requiresResource = item.operation == "attach"
        if ["draft","reopen","send","reconcile"].contains(item.operation) {
            item.optionalScopes = ["mail.attachment","mail.body"]
        }
        return item
    }

    static func review(_ request: HostRequest) async throws -> String? {
        guard request.profile == "outlook", request.capability == "service",
              let route = composeRoutes.first(where:{ $0.operation == request.operation["id"]?.text }),
              ["localdraft","draft","send"].contains(route.operation) else { return nil }
        let mail = try await OutlookMail(route.authorize(request,transport:.init()))
        let local = route.operation == "localdraft", sending = route.operation == "send"
        let letter = try MailCompose(request.input,sending:sending,local:local)
        if local {
            return "LOCAL DRAFT ONLY\n" + String(decoding:try JSONEncoder.sortedComponent(.object(letter.json)),as:UTF8.self)
        }
        let identity: String?
        if sending {
            let pin: MailIdentity = try mail.resolve("identity",request.input.field("identity"))
            guard pin.address == letter.fields["from"] else { throw ComponentAdapterError.conflict }
            identity = pin.address
        } else { identity = nil }
        let files = try letter.attachments.map { (try mail.resolve("attachment",$0) as OutlookAttachment).file }
        return try letter.review(identity:identity,files:files)
    }
}

extension OutlookMail {
    func composeAction() async throws -> CJ {
        let request = session.request, name = session.route.operation
        guard request.caller == "view", name == "attach" ? request.selector == "attachments" : request.selector == nil
        else { throw ComponentAdapterError.denied }
        switch name {
        case "localdraft","localopen","localdrafts": return try await MailStorage.offline(session)
        case "identities":
            let pin = try await identity()
            let item: CJ = try .object(["identity":.string(issue("identity",pin)),"from":.string(pin.address),
                                        "replyTo":.string(""),"bcc":.string("")])
            return .object(["status":.string("ok"),"items":.array([item])])
        case "compose":
            _ = try await selected()
            let row = try await selected(Self.originFields)
            var fields = try template(row,from:input.field("from"),mode:input.field("mode")).json
            fields["status"] = .string("ok")
            return .object(fields)
        case "attach": return try await attach()
        case "draft": return try await saveDraft()
        case "reopen": return try await draftOutput(readDraft(),status:"ok")
        case "send": return try await submit()
        case "reconcile": return try await reconcile()
        default: throw ComponentAdapterError.denied
        }
    }

    func identity() async throws -> MailIdentity {
        let row = try await get([],"id,mail")
        let id = try row.field("id")
        guard account.subject.split(separator:":").last == Substring(id) else { throw ComponentAdapterError.conflict }
        return try MailIdentity(id:id,address:MailCompose.address(row.field("mail")),digest:TaskBasis.fingerprint(row))
    }

    static let originFields = revision + ",subject,body,from,replyTo,toRecipients,ccRecipients"
    static let draftFields = originFields + ",sender,bccRecipients,hasAttachments"

    static func addresses(_ row: CJ, _ key: String) throws -> [String] {
        let graph = ["to":"toRecipients","cc":"ccRecipients","bcc":"bccRecipients"][key] ?? key
        guard let field = row[graph], field != .null else { return [] }
        let list = ["from","sender"].contains(graph) ? [field] : field.arrayValue
        guard let list, list.count <= 100 else { throw ComponentAdapterError.invalid }
        return try list.map {
            guard let email = $0["emailAddress"] else { throw ComponentAdapterError.invalid }
            return try MailCompose.address(email.field("address"))
        }
    }

    func template(_ row: CJ, from: String, mode: String) throws -> MailCompose {
        let (bytes,type) = try Self.body(row)
        let text = try ContentHost.plainText(body:bytes,mediaType:type)
        let sender = try Self.addresses(row,"from"), reply = try Self.addresses(row,"replyTo")
        let subject = row["subject"]?.text ?? ""
        let title = [mode,sender.joined(separator:", "),"Reply-To: " + reply.joined(separator:", "),subject]
            .joined(separator:" · ")
        let pin = try MailOrigin(id:Self.remote(row),mode:mode,digest:TaskBasis.fingerprint(row))
        return try MailCompose.template(mode:mode,from:from,sender:sender,reply:reply,to:Self.addresses(row,"to"),
            cc:Self.addresses(row,"cc"),subject:subject,text:text,source:issue("original",pin),title:title)
    }

    func origin(_ pin: MailOrigin, from: String) async throws -> MailCompose {
        guard session.route.scopes.contains("mail.body") else { throw ComponentAdapterError.denied }
        let row = try await message(pin.id,fields:Self.originFields)
        guard try TaskBasis.fingerprint(row) == pin.digest else { throw ComponentAdapterError.conflict }
        return try template(row,from:from,mode:pin.mode)
    }

    struct Draft {
        let row: CJ
        let letter: MailCompose
        let record: MailStorage.Remote
        let key: String
    }

    func draftKey(_ id: String) throws -> String {
        try TaskBasis.fingerprint([account.workspace.uuidString,account.origin,account.subject,id])
    }

    // Token ciphertext is randomized. Compare the underlying exact original,
    // fields, names, byte counts and hashes, never token spelling.
    func digest(_ letter: MailCompose) throws -> String {
        var fields = letter.fields
        if let value = fields["source"], !value.isEmpty {
            let pin: MailOrigin = try resolve("original",value)
            fields["source"] = try TaskBasis.fingerprint(pin)
        }
        fields["attachments"] = try TaskBasis.fingerprint(letter.attachments.map {
            let file = (try resolve("attachment",$0) as OutlookAttachment).file
            return [file.name,String(file.size),file.digest]
        })
        return try TaskBasis.fingerprint(fields)
    }

    func unpack(_ row: CJ, original: MailOrigin?) async throws -> MailCompose {
        guard row["body"]?["contentType"]?.text.lowercased() == "text",
              let body = row["body"]?["content"]?.stringValue, let subject = row["subject"]?.stringValue,
              let attached = row["hasAttachments"]?.boolValue else { throw ComponentAdapterError.conflict }
        var fields = [String:CJ]()
        for key in MailCompose.headers { fields[key] = .string(try Self.addresses(row,key).joined(separator:", ")) }
        let sender = try Self.addresses(row,"sender")
        guard sender.isEmpty || sender == [fields["from"]?.text] else { throw ComponentAdapterError.conflict }
        fields["body"] = .string(body.replacingOccurrences(of:"\r\n",with:"\n"))
        fields["subject"] = .string(subject)
        fields["source"] = .string("")
        fields["sourceTitle"] = .string("")
        if let original {
            let source = try await origin(original,from:fields["from"]?.text ?? "")
            fields["source"] = source.json["source"]
            fields["sourceTitle"] = source.json["sourceTitle"]
        }
        let files = try await attached ? remoteFiles(row) : []
        guard attached == !files.isEmpty else { throw ComponentAdapterError.conflict }
        fields["attachments"] = .string(try files.map { try issue("attachment",$0.0) }.joined(separator:","))
        return try MailCompose(.object(fields))
    }

    func readDraft() async throws -> Draft {
        let folderID = try await folder("drafts")
        let meta = try await selected()
        guard meta["isDraft"] == .bool(true), meta["parentFolderId"] == .string(folderID) else {
            throw ComponentAdapterError.conflict
        }
        let key = try draftKey(Self.remote(meta))
        guard let record = await session.request.store.snapshot().components.mail?.remote[key],
              record.scope == scope else { throw ComponentAdapterError.denied }
        let row = try await selected(Self.draftFields)
        guard try TaskBasis.fingerprint(row) == record.digest else { throw ComponentAdapterError.conflict }
        let letter = try await unpack(row,original:record.origin)
        return Draft(row:row,letter:letter,record:record,key:key)
    }

    func draftOutput(_ draft: Draft, status: String) throws -> CJ {
        var fields = draft.letter.json
        fields["status"] = .string(status)
        fields["id"] = .string(try issue("message",Self.remote(draft.row)))
        fields["version"] = .string(try version(draft.row))
        return .object(fields)
    }

    func saveDraft() async throws -> CJ {
        let mail = try MailCompose(input)
        let from = try input.field("from")
        guard try await identity().address == from else { throw ComponentAdapterError.conflict }
        let folderID = try await folder("drafts")
        let source: MailOrigin?
        if let token = mail.fields["source"], !token.isEmpty {
            let pin: MailOrigin = try resolve("original",token)
            guard try await origin(pin,from:from).json["sourceTitle"] == input["sourceTitle"] else {
                throw ComponentAdapterError.conflict
            }
            source = pin
        } else { source = nil }
        var payload: [String:CJ] = [
            "subject":mail.json["subject"] ?? .string(""),
            "body":.object(["contentType":.string("Text"),"content":mail.json["body"] ?? .string("")])
        ]
        for (key,values) in mail.recipients where !values.isEmpty {
            let items = values.map { CJ.object(["emailAddress":.object(["address":.string($0)])]) }
            if key == "from" { payload["from"] = items.first }
            else { payload[key == "replyTo" ? key : key + "Recipients"] = .array(items) }
        }
        let files = try await upload(mail)
        if !files.isEmpty { payload["attachments"] = .array(files) }
        let response = try await session.send(.post(.object(payload)),path:["me","messages"],headers:Self.prefer)
        let created = try OutlookOAuth.json(response,status:201)
        let id = try Self.remote(created)
        guard created["isDraft"] == .bool(true), created["parentFolderId"] == .string(folderID)
        else { throw ComponentAdapterError.unknown }
        let row = try await message(id,fields:Self.draftFields,pinned:.string(version(created)))
        let confirmed = try await unpack(row,original:source)
        guard try digest(mail) == digest(confirmed) else { throw ComponentAdapterError.unknown }
        let key = try draftKey(id)
        let record = try MailStorage.Remote(scope:scope,origin:source,digest:TaskBasis.fingerprint(row))
        try await session.request.store.update { state in
            var storage = state.components.mail ?? MailStorage()
            guard storage.remote.count < 50000, storage.remote[key] == nil else { throw ComponentAdapterError.conflict }
            storage.remote[key] = record
            state.components.mail = storage
        }
        return try draftOutput(Draft(row:row,letter:confirmed,record:record,key:key),status:"verified")
    }
}
