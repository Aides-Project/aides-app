import AidesCore
import Foundation

extension FastmailReader {
    static func addresses(_ row: CJ, _ key: String) throws -> [String] {
        guard let value = row[key], value != .null else { return [] }
        guard let list = value.arrayValue, list.count <= 100 else { throw ComponentAdapterError.invalid }
        return try list.map { try MailCompose.address($0.field("email")) }
    }

    func identityRows(_ id: String? = nil) async throws -> [CJ] {
        let page = try await client.get(.identity, ids:id.map { [$0] }, properties:["id","email","replyTo","bcc","name"])
        return try (page["list"]?.list ?? []).compactMap { row in
            let address = try MailCompose.address(row.field("email"))
            // RFC 8621 §6 permits arbitrary local parts for a catch-all.
            // Aides only offers concrete sender identities, never a pattern.
            guard !address.hasPrefix("*@") else { return nil }
            let pin = try MailIdentity(id:row.field("id"), address:address, digest:TaskBasis.fingerprint(row))
            return try .object(["identity":.string(refs.encode("identity",pin)), "from":.string(address),
                "replyTo":.string(Self.addresses(row,"replyTo").joined(separator:", ")),
                "bcc":.string(Self.addresses(row,"bcc").joined(separator:", "))])
        }
    }

    func identities() async throws -> CJ {
        try await .object(["status":.string("ok"), "items":.array(identityRows())])
    }

    static let originFields = revision + ["subject","from","replyTo","to","cc","messageId","references",
                                           "bodyStructure","textBody","htmlBody","bodyValues"]

    func template(_ row: CJ, mode: String, from: String) throws -> MailCompose {
        let (bytes,type) = try Self.body(row)
        let text = try type == "text/plain" ? String(decoding:bytes, as:UTF8.self)
            : ContentProjection(body:bytes, mediaType:type).plainText
        let sender = try Self.addresses(row,"from")
        let reply = try Self.addresses(row,"replyTo")
        let subject = row["subject"]?.text ?? ""
        let pin = try MailOrigin(id:row.field("id"), mode:mode, digest:TaskBasis.fingerprint(row))
        let title = [mode, sender.joined(separator:", "), "Reply-To: " + reply.joined(separator:", "), subject]
            .joined(separator:" · ")
        return try MailCompose.template(mode:mode, from:from, sender:sender, reply:reply,
            to:Self.addresses(row,"to"), cc:Self.addresses(row,"cc"), subject:subject, text:text,
            source:refs.encode("original",pin), title:title)
    }

    func compose() async throws -> CJ {
        let (row,_) = try await selected(Self.originFields,bytes:256 << 10)
        var result = try template(row, mode:input.field("mode"), from:input.field("from")).json
        result["status"] = .string("ok")
        return .object(result)
    }

    func original(_ pin: MailOrigin, from: String) async throws -> (MailCompose,[String:CJ]) {
        guard client.scopes.contains("mail.body") else { throw ComponentAdapterError.denied }
        let page = try await client.get(.email, ids:[pin.id], properties:Self.originFields, bodyBytes:256 << 10)
        guard let item = page["list"]?.list.first, try TaskBasis.fingerprint(item) == pin.digest else {
            throw ComponentAdapterError.conflict
        }
        let template = try template(item,mode:pin.mode,from:from)
        var fields: [String:CJ] = [:]
        if pin.mode != "forward", let message = item["messageId"]?.strings.first {
            let ids = (item["references"]?.strings ?? []) + [message]
            guard ids.count <= 100, ids.allSatisfy({
                $0.utf8.count <= 998 && $0.wholeMatch(of:/[^\s@<>]+@[^\s@<>]+/) != nil
                    && ComponentContentText.safe($0, multiline:false)
            }) else { throw ComponentAdapterError.invalid }
            fields["inReplyTo"] = .array([.string(message)])
            fields["references"] = .array(ids.map(CJ.string))
        }
        return (template,fields)
    }

    func attach() async throws -> CJ {
        let request = session.request
        let scope = try await HostFiles.scope(request)
        let handle = try input.field("handle")
        let file = try await HostFileVault.shared.resolve(handle, scope:scope, action:"read")
        let name = try ContentPartBudget.attachmentName(file.name)
        guard input["name"] == .string(name), name.utf8.count <= 255 else { throw ComponentAdapterError.conflict }
        let data = try await HostFiles.read(request,handle:handle,limit:8 << 20)
        let digest = ComponentAdapterHost.digest(data)
        guard input["digest"] == .string(digest) else { throw ComponentAdapterError.conflict }
        let reply = try await client.upload(data)
        let pin = try MailAttachment(blob:reply.field("blobId"),name:name,size:data.count,digest:digest)
        try await checkAttachment(pin)
        return try .object(["status":.string("verified"),"attachment":.string(refs.encode("attachment",pin)),
                            "name":.string(name),"digest":.string(digest)])
    }

    func checkAttachment(_ pin: MailAttachment) async throws {
        guard client.scopes.contains("mail.attachment"), (0...(8 << 20)).contains(pin.size) else {
            throw ComponentAdapterError.denied
        }
        let bytes = try await client.download(blobID:pin.blob,limit:max(1,pin.size))
        guard bytes.count == pin.size, ComponentAdapterHost.digest(bytes) == pin.digest else {
            throw ComponentAdapterError.conflict
        }
    }
}
