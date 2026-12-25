import AidesCore
import Foundation

extension GmailMail {
    func digest(_ letter: MailCompose) throws -> String {
        var fields = letter.fields
        if let value = fields["source"], !value.isEmpty {
            let pin: MailOrigin = try resolve("original",value)
            fields["source"] = try TaskBasis.fingerprint(pin)
        }
        fields["attachments"] = try TaskBasis.fingerprint(letter.attachments.map {
            let file = (try resolve("attachment",$0) as GmailAttachment).file
            return [file.name,String(file.size),file.digest]
        })
        return try TaskBasis.fingerprint(fields)
    }

    func submit() async throws -> CJ {
        let letter = try MailCompose(input,sending:true)
        let pin: MailIdentity = try resolve("identity",input.field("identity"))
        guard pin.address == letter.fields["from"], try await identity().digest == pin.digest
        else { throw ComponentAdapterError.conflict }
        let draft = try await readDraft()
        let confirmed = try await MailCompose(draftOutput(draft,status:"ok"),sending:true)
        guard try digest(letter) == digest(confirmed) else { throw ComponentAdapterError.conflict }
        let request = session.request
        let messageID = draft.mime.nonce.uuidString + "@aides.invalid"
        var receipt = try MailSubmission(operation:request.id,scope:scope,key:draft.key,email:Self.remote(draft.row),
            identity:pin.digest,baseline:draft.digest,blob:ComponentAdapterHost.digest(draft.mime.data),
            sent:messageID,drafts:draft.container)
        // A container may change on another device. Recheck its immutable
        // message version, then supply exactly the bytes that were approved.
        _ = try await fetch(draft.container)
        let args: CJ = .object(["id":.string(draft.container),
                                "message":.object(["raw":.string(GmailMIME.encode(draft.mime.data))])])
        try await GmailBackoff.shared.check(account.generation)
        receipt = try await receipt.reserve(request)
        let response = try await session.send(.post(args),path:["drafts","send"])
        switch response.status {
        case 200:
            let result = try GmailOAuth.json(response)
            let id = try Self.remote(result)
            guard id != receipt.email else { throw ComponentAdapterError.unknown }
            receipt.submission = id
            receipt.status = "accepted"
            _ = try await receipt.record(request)
            return try await verifySent(receipt)
        case 400,401,403,404,409,412,422,429:
            if let refusal = GmailRefusal(response) {
                await GmailBackoff.shared.record(refusal,for:account.generation)
            }
            receipt.status = "rejected"
            return try await receipt.record(request)
        default: throw ComponentAdapterError.unknown
        }
    }
    func reconcile() async throws -> CJ {
        let all = await session.request.store.snapshot().components.mail?.submissions ?? [:]
        let receipt: MailSubmission?
        if let value = input["operation"], value != .string("") {
            guard let id = value.uuid, let found = all[id], found.scope == scope else { throw ComponentAdapterError.denied }
            receipt = found
        } else {
            receipt = all.values.filter { $0.scope == scope }.max { $0.sequence < $1.sequence }
        }
        guard let receipt else { return .object(["status":.string("empty")]) }
        return try await verifySent(receipt)
    }

    private func verifySent(_ receipt: MailSubmission) async throws -> CJ {
        guard ["accepted","unknown"].contains(receipt.status), session.route.scopes.contains("mail.list")
        else { return receipt.result }
        let request = session.request
        guard let record = await request.store.snapshot().components.mail?.remote[receipt.key],
              record.scope == scope, record.digest == receipt.baseline else { throw ComponentAdapterError.denied }
        do {
            let id: String
            if let submitted = receipt.submission { id = submitted }
            else {
                let matches = try await get(["messages"],[.init(name:"labelIds",value:"SENT"),
                    .init(name:"maxResults",value:"2"),.init(name:"q",value:"rfc822msgid:" + receipt.sent)])
                guard matches["nextPageToken"] == nil, let rows = matches["messages"]?.arrayValue, rows.count == 1
                else { return receipt.result }
                id = try Self.remote(rows[0])
            }
            let row = try await get(["messages",id],[.init(name:"format",value:"metadata"),
                .init(name:"metadataHeaders",value:"Message-ID"),.init(name:"metadataHeaders",value:"From")])
            guard row["id"] == .string(id), id != receipt.email, let payload = row["payload"],
                  try Self.labels(row).contains("SENT"), try !Self.labels(row).contains("DRAFT"),
                  try Self.header(payload,"Message-ID") == "<" + receipt.sent + ">",
                  let address = try Self.addresses(payload,"From").onlyGmailAddress,
                  try TaskBasis.fingerprint([account.subject,address]) == receipt.identity else { return receipt.result }
            if receipt.submission == nil {
                // A Message-ID alone cannot prove a lost response. Confirm
                // deletion of the exact draft and compare all original bytes.
                guard session.route.scopes.contains("mail.body"),
                      session.route.scopes.contains("mail.attachment") else { return receipt.result }
                let old = try await checked(session.send(.get,path:["drafts",receipt.drafts],query:[.init(name:"fields",value:"id")]))
                guard old.status == 404 else { return receipt.result }
                let sent = try await get(["messages",id],[.init(name:"format",value:"raw")],limit:5 << 20)
                guard sent["id"] == .string(id), try Self.labels(sent).contains("SENT"),
                      try ComponentAdapterHost.digest(Self.decode(sent.field("raw"),limit:3 << 20)) == receipt.blob
                else { return receipt.result }
            }
            var proven = receipt
            proven.submission = id
            proven.status = "verified"
            proven.filed = true
            return try await proven.record(request)
        } catch {
            try await session.check()
            return receipt.result
        }
    }
}

private extension Array where Element == String {
    var onlyGmailAddress: String? { count == 1 ? first : nil }
}
