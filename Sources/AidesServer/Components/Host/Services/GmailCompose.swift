import AidesCore
import Foundation

extension GmailService {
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
            if ["send","reconcile"].contains(item.operation) { item.optionalScopes.insert("mail.list") }
        }
        return item
    }

    private static func accountName(_ mail: GmailMail) -> String { GmailMail.display(mail.account.name) }

    static func review(_ request: HostRequest) async throws -> String? {
        guard request.profile == "gmail", request.capability == "service",
              let route = composeRoutes.first(where:{ $0.operation == request.operation["id"]?.text }),
              ["localdraft","draft","send"].contains(route.operation) else { return nil }
        let mail = try await GmailMail(route.authorize(request,transport:.init()))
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
        let files = try letter.attachments.map { (try mail.resolve("attachment",$0) as GmailAttachment).file }
        return try "Gmail · " + Self.accountName(mail) + "\n" + letter.review(identity:identity,files:files)
    }
}

extension GmailMail {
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
            let row = try await selected(full:true)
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
        let access = try await session.request.accountSecret(account,requiring:session.route.scopes)
        try await session.check()
        let info = try await GmailOAuth.userInfo(access,transport:session.transport,beforeWrite:session.check)
        try await session.check()
        guard info["sub"] == .string(account.subject) else { throw ComponentAdapterError.denied }
        let address = try GmailOAuth.address(info)
        return try MailIdentity(id:account.subject,address:address,digest:TaskBasis.fingerprint([account.subject,address]))
    }

    // Deliberately reject groups, ambiguous display names and invalid addresses.
    static func addresses(_ payload: CJ, _ key: String) throws -> [String] {
        let raw = try header(payload,key)
        if raw.isEmpty { return [] }
        guard ComponentContentText.safe(raw,multiline:false) else { throw ComponentAdapterError.invalid }
        return try raw.components(separatedBy:",").map {
            let value = $0.trimmingCharacters(in:.whitespaces)
            if let start = value.firstIndex(of:"<"), value.last == ">" {
                let label = value[..<start]
                guard !label.contains("@"), !label.contains(":"), !label.contains(";") else { throw ComponentAdapterError.invalid }
                return try MailCompose.address(String(value[value.index(after:start)...].dropLast()))
            }
            return try MailCompose.address(value)
        }
    }

    func template(_ row: CJ, from: String, mode: String) throws -> MailCompose {
        guard let payload = row["payload"], try !Self.labels(row).contains("DRAFT") else { throw ComponentAdapterError.invalid }
        let (bytes,type) = try Self.body(row)
        let text = try ContentHost.plainText(body:bytes,mediaType:type)
        let sender = try Self.addresses(payload,"From"), reply = try Self.addresses(payload,"Reply-To")
        let subject = try Self.header(payload,"Subject")
        let title = [mode,sender.joined(separator:", "),"Reply-To: " + reply.joined(separator:", "),subject]
            .joined(separator:" · ")
        let pin = try MailOrigin(id:Self.remote(row),mode:mode,digest:TaskBasis.fingerprint(row))
        return try MailCompose.template(mode:mode,from:from,sender:sender,reply:reply,to:Self.addresses(payload,"To"),
            cc:Self.addresses(payload,"Cc"),subject:subject,text:text,source:issue("original",pin),title:title)
    }

    func origin(_ pin: MailOrigin, from: String) async throws -> (mail:MailCompose, reply:String?) {
        guard session.route.scopes.contains("mail.body") else { throw ComponentAdapterError.denied }
        let row = try await message(pin.id,full:true)
        guard try TaskBasis.fingerprint(row) == pin.digest, let payload = row["payload"]
        else { throw ComponentAdapterError.conflict }
        let result = try template(row,from:from,mode:pin.mode)
        let value = try Self.header(payload,"Message-ID")
        if pin.mode == "forward" || value.isEmpty { return (result,nil) }
        guard value.wholeMatch(of:/<[A-Za-z0-9_.+-]{1,128}@[A-Za-z0-9.-]{1,255}>/) != nil
        else { throw ComponentAdapterError.invalid }
        return (result,value)
    }
}
