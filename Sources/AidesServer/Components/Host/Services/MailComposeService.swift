import AidesCore
import Foundation

/// IMAP and SMTP are independent grants. No lookup of a second account by
/// address, name or host, even for the two iCloud presets.
enum MailComposeService: ServiceAdapter {
    static let providers = IMAPService.providers.merging([
        "smtp":"https://smtp.invalid","icloudsmtp":"https://smtp.mail.me.com"
    ]) { first,_ in first }

    static let routes: [ServiceRoute] = providers.flatMap { profile, origin -> [ServiceRoute] in
        func route(_ operation:String,_ scopes:Set<String>,_ fields:Set<String>, _ action:String = "read") -> ServiceRoute {
            var result = ServiceRoute(profile:profile,operation:operation,action:action,origin:origin,
                endpoint:.specialized,methods:["appPassword"],scopes:scopes,callers:["view"],
                inputs:fields,requiresResource:operation == "attach")
            if ["draft","reopen","send"].contains(operation) {
                result.optionalScopes = ["mail.attachment"]
                if IMAPService.providers[profile] != nil { result.optionalScopes.insert("mail.body") }
            }
            return result
        }
        var rows = [
            route("localdraft",["mail.draft"],MailCompose.keys.union(["local","revision"]),"create"),
            route("localdrafts",["mail.draft"],[]),
            route("localopen",["mail.draft"],["local","revision"]),
            route("attach",["mail.attachment"],["resource","handle","name","digest"],"create"),
            route("draft",["mail.draft"],MailCompose.keys,"create")
        ]
        if IMAPService.providers[profile] != nil {
            rows.append(route("compose",["mail.body"],["id","version","mode","from"]))
            rows.append(route("reopen",["mail.draft"],["id","version"]))
        } else {
            rows.append(route("identities",["mail.send"],[]))
            rows.append(route("send",["mail.send","mail.draft"],MailCompose.keys.union(["identity","id","version"]),"send"))
            rows.append(route("reconcile",["mail.send"],["operation"]))
        }
        return rows
    }

    static func review(_ request:HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ $0.profile == request.profile && $0.operation == request.operation["id"]?.text }),
              ["draft","localdraft","send"].contains(route.operation) else { return nil }
        let session = try await route.authorize(request,transport:.init())
        let writer = try MailWriter(session)
        let local = route.operation == "localdraft", sending = route.operation == "send"
        let mail = try MailCompose(request.input,sending:sending,local:local)
        let original = try await writer.reply(mail)
        let details = try original?.summary() ?? ""
        if local && original == nil {
            return "LOCAL DRAFT ONLY\n" + String(decoding:try JSONEncoder.sortedComponent(.object(mail.json)),as:UTF8.self)
        }
        let attachments = try writer.pins(mail).map(\.file)
        let account = try session.principal()
        let address = account.endpoint ?? (account.declaration == "icloud" ?
            "imaps://imap.mail.me.com:993" : "smtp+starttls://smtp.mail.me.com:587")
        let identity = sending ? try writer.identity(mail):nil
        if sending { _ = try await writer.staged(mail) }
        let review = try mail.review(identity:identity,files:attachments)
        let label = !sending && writer.smtp ? review.replacingOccurrences(of:"SAVE REMOTE DRAFT",
            with:local ? "LOCAL DRAFT ONLY" : "STAGE LOCALLY",options:.anchored) : review
        let check = sending && original != nil ? "Recheck IMAP original before SMTP submission.\n" : ""
        return account.name + " · " + address + "\n" + details + check + label
    }

    static func execute(_ session:ServiceSession) async throws -> CJ {
        let writer = try MailWriter(session)
        switch session.route.operation {
        case "localdraft","localopen","localdrafts":
            if writer.smtp, session.route.operation == "localdraft" {
                _ = try await writer.reply(MailCompose(session.request.input,local:true))
            }
            let output = try await MailStorage.offline(session)
            if writer.smtp, session.route.operation == "localopen" {
                _ = try await writer.reply(MailCompose(output,local:true))
            }
            return output
        case "attach": return try await writer.attach()
        case "identities": return try writer.identities()
        case "reconcile": return try await writer.reconcile()
        case "send": return try await writer.submit()
        case "draft": return try await writer.save()
        case "compose": return try await IMAPReader(session).compose()
        case "reopen": return try await IMAPReader(session).reopen()
        default: throw ComponentAdapterError.denied
        }
    }
}

struct MailWriter: Sendable {
    let session:ServiceSession
    let scope:String
    let refs:MailPins
    let smtp:Bool
    var input:CJ { session.request.input }

    init(_ session:ServiceSession) throws {
        let account = try session.principal()
        guard session.request.caller == "view", account.declaration == session.route.profile,
              session.route.operation == "attach" ? session.request.selector == "attachments" : session.request.selector == nil
        else { throw ComponentAdapterError.denied }
        smtp = IMAPService.providers[session.route.profile] == nil
        if smtp { _ = try SMTPClient.endpoint(account) } else { _ = try IMAPClient.endpoint(account) }
        self.session = session
        scope = try MailStorage.scope(session)
        refs = try MailPins(session)
    }

    /// Reserve the IMAP Message-ID and exact MIME digest before APPEND.
    /// For SMTP only the approved local payload digest is needed.
    func reserve(key:String,digest:String,origin:MailOrigin?) async throws {
        let request = session.request, account = try session.principal()
        try await session.check()
        try await request.store.update { state in
            var storage = state.components.mail ?? MailStorage()
            guard state.components.receipts[request.id]?["status"] == .string("dispatching"),
                  state.components.connections[account.id] == (try CJ.encoding(account)),
                  state.components.settings[request.binding.id] == request.settings,
                  try state.activeBinding(request.binding.id).generation == request.binding.generation,
                  try state.activeBinding(request.binding.id).version == request.binding.version,
                  storage.remote[key] == nil, storage.remote.count < 50000 else {
                throw ComponentAdapterError.conflict
            }
            storage.remote[key] = .init(scope:scope,origin:origin,digest:digest)
            state.components.mail = storage
        }
    }

    func save() async throws -> CJ {
        let mail = try MailCompose(input)
        let files = try await files(mail)
        if !smtp { return try await IMAPReader(session).append(mail,files:files,writer:self) }
        _ = try await reply(mail)
        guard mail.fields["from"] == (try session.principal().subject) else {
            throw ComponentAdapterError.conflict
        }
        let key = try TaskBasis.fingerprint([scope,"smtp",session.request.id.uuidString])
        let digest = try TaskBasis.fingerprint(mail.fields)
        try await reserve(key:key,digest:digest,origin:nil)
        var result = mail.json
        result["id"] = .string(try refs.seal("stage",key))
        result["version"] = .string(try refs.seal("stage-version",[key,digest]))
        result["status"] = .string("verified")
        return .object(result)
    }

    func identities() throws -> CJ {
        let address = try session.principal().subject
        return try .object(["status":.string("ok"),"items":.array([.object([
            "identity":.string(refs.seal("identity",address)),"from":.string(address),
            "replyTo":.string(""),"bcc":.string("")])])])
    }

    func identity(_ mail:MailCompose) throws -> String {
        let value:String = try refs.read("identity",input.field("identity"))
        guard value == (try session.principal().subject), mail.fields["from"] == value else { throw ComponentAdapterError.conflict }
        return value
    }

    func staged(_ mail:MailCompose) async throws -> String {
        let key:String = try refs.read("stage",input.field("id"))
        let version:[String] = try refs.read("stage-version",input.field("version"))
        let state = await session.request.store.snapshot()
        guard let stored = state.components.mail?.remote[key], stored.scope == scope,
              version == [key,stored.digest], stored.digest == (try TaskBasis.fingerprint(mail.fields))
        else { throw ComponentAdapterError.conflict }
        return key
    }

    func submit() async throws -> CJ {
        let mail = try MailCompose(input,sending:true)
        _ = try identity(mail)
        let key = try await staged(mail)
        let attachments = try await files(mail)
        let original = try await reply(mail)
        let response = try await SMTPClient.submit(session,mail:mail,files:attachments,key:key,reply:original)
        return result(session.request.id,response)
    }

    private func result(_ id:UUID,_ receipt:SMTPReceipt?) -> CJ {
        var values:[String:CJ] = ["status":.string(receipt?.status.rawValue ?? "unknown"),
                                  "operation":.id(id),"filed":.bool(false)]
        if let receipt {
            values["recipients"] = .array(receipt.recipients.map { .int($0 ?? 0) })
            if let code = receipt.code { values["code"] = .int(code) }
        }
        return .object(values)
    }

    func reconcile() async throws -> CJ {
        let records = await session.request.store.snapshot().components.mail?.submissions ?? [:]
        let row: MailSubmission?
        if let value = input["operation"], value != .string("") {
            guard let id = value.uuid else { throw ComponentAdapterError.invalid }
            row = records[id]
        } else {
            row = records.values.filter { $0.scope == scope }.max { $0.sequence < $1.sequence }
        }
        guard let row, row.scope == scope else { return .object(["status":.string("empty")]) }
        return result(row.operation,SMTPReceipt.read(row))
    }
}
