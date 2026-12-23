import AidesCore
import Foundation

extension IMAPReader {
    private func template(_ ref:IMAPReference,version:String,mode:String,from:String, prior:IMAPOriginalProof? = nil) async throws -> MailCompose {
        try client.require("mail.body")
        let data = try await client.content(ref,version:version)
        let mime = try MailMIME(data)
        let (body,type) = try mime.body()
        let text = try ContentHost.plainText(body:body,mediaType:type)
        let header = mime.headers
        let sender = try header.addresses("from")
        let reply = try header.addresses("reply-to")
        let subject = MailHeaders.decoded(header["subject"])
        let title = [mode,sender.joined(separator:", "),"Reply-To: " + reply.joined(separator:", "),subject]
            .joined(separator:" · ")
        let id = try JSONEncoder().encode(ref).base64EncodedString()
        let digest = ComponentAdapterHost.digest(data)
        guard prior == nil || prior?.content == digest else { throw ComponentAdapterError.conflict }
        var origin = MailOrigin(id:id,mode:mode,digest:version)
        if let invocation = session.request.mailInvocation {
            let state = await session.request.store.snapshot()
            let proof = try IMAPOriginalProof(id:prior?.id ?? UUID(),lease:invocation.mailLease(state),
                content:digest,from:from,title:TaskBasis.fingerprint(title),
                messageID:mode == "forward" ? nil : IMAPMessage.messageID(data))
            origin.imap = proof
        }
        return try MailCompose.template(mode:mode,from:from,sender:sender,reply:reply,to:header.addresses("to"),
            cc:header.addresses("cc"),subject:subject,text:text,source:refs.seal("original",origin),title:title)
    }

    func compose() async throws -> CJ {
        let (ref,version) = try selected()
        var fields = try await template(ref,version:version,mode:input.field("mode"),from:input.field("from")).json
        fields["status"] = .string("ok")
        return .object(fields)
    }

    private func original(_ origin:MailOrigin,from:String) async throws -> MailCompose {
        guard let data = Data(base64Encoded:origin.id) else { throw ComponentAdapterError.conflict }
        let ref = try JSONDecoder().decode(IMAPReference.self,from:data)
        return try await template(ref,version:origin.digest,mode:origin.mode,from:from,prior:origin.imap)
    }

    private func key(_ id:UUID) throws -> String {
        try TaskBasis.fingerprint([MailStorage.scope(session),"imap",id.uuidString])
    }

    func append(_ mail:MailCompose,files:[SMTPAttachment],writer:MailWriter) async throws -> CJ {
        let request = session.request
        let destination = try await role("drafts")
        var source:MailOrigin?
        if let token = mail.fields["source"], !token.isEmpty {
            let origin:MailOrigin = try refs.read("original",token)
            let check = try await original(origin,from:input.field("from"))
            guard check.fields["sourceTitle"] == mail.fields["sourceTitle"] else { throw ComponentAdapterError.conflict }
            source = origin
        }
        let mime = try SMTPMessage.draft(mail,files:files,id:request.id)
        try await writer.reserve(key:key(request.id),digest:ComponentAdapterHost.digest(mime),origin:source)
        let saved = try await client.appendDraft(folder:destination,mime:mime)
        var fields = try pin(saved)
        fields.merge(mail.json) { _,new in new }
        fields["status"] = .string("verified")
        return .object(fields)
    }

    /// After a disconnect only read the selected remote draft. The durable
    /// Message-ID and digest link a previous APPEND without replaying it.
    func reopen() async throws -> CJ {
        let (ref,version) = try selected()
        let item = try await client.message(ref)
        guard item.draft, item.version == version, ref.folder == (try await role("drafts")) else {
            throw ComponentAdapterError.conflict
        }
        let data = try await client.content(ref,version:version)
        guard let messageID = IMAPMessage.messageID(data), messageID.hasSuffix("@aides.invalid>"),
              let id = UUID(uuidString:String(messageID.dropFirst().dropLast("@aides.invalid>".count))),
              let record = try await session.request.store.snapshot().components.mail?.remote[key(id)],
              record.scope == (try MailStorage.scope(session)), record.digest == ComponentAdapterHost.digest(data)
        else { throw ComponentAdapterError.conflict }
        let mime = try MailMIME(data,attachments:session.route.scopes.contains("mail.attachment"))
        let header = mime.headers
        guard mime.files.isEmpty && !header["content-type"].lowercased().hasPrefix("multipart/")
                || session.route.scopes.contains("mail.attachment") else { throw ComponentAdapterError.denied }
        var tokens = [String]()
        for (index,file) in mime.files.enumerated() {
            let pin = MailAttachment(blob:String(index),name:file.name,size:file.bytes.count,
                                     digest:ComponentAdapterHost.digest(file.bytes))
            let remote = IMAPAttachment(message:ref,version:version,item:pin)
            tokens.append(try refs.seal("compose-file",MailFilePin(file:pin,original:remote)))
        }
        let (body,type) = try mime.body()
        guard type == "text/plain" else { throw ComponentAdapterError.unavailable }
        var fields:[String:CJ] = ["subject":.string(MailHeaders.decoded(header["subject"])),
            "body":.string(String(decoding:body,as:UTF8.self)),"attachments":.string(tokens.joined(separator:",")),
            "source":.string(""),"sourceTitle":.string("")]
        for field in MailCompose.headers {
            fields[field] = .string(try header.addresses(field == "replyTo" ? "reply-to":field).joined(separator:", "))
        }
        if let origin = record.origin {
            let source = try await original(origin,from:fields["from"]?.stringValue ?? "")
            fields["source"] = source.json["source"]
            fields["sourceTitle"] = source.json["sourceTitle"]
        }
        var result = try MailCompose(.object(fields)).json
        result.merge(try pin(item)) { _,new in new }
        result["status"] = .string("ok")
        return .object(result)
    }
}
