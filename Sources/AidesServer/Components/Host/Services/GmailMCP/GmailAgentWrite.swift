import AidesCore
import Foundation

extension GmailMCPMail {
    static func proposal(_ input: CJ) throws -> Self {
        guard let fields = input.objectValue, Set(fields.keys) == ["to","cc","subject","body"],
              let cc = input["cc"]?.stringValue else { throw ComponentAdapterError.invalid }
        func addresses(_ value: String) throws -> [String] {
            guard value.utf8.count <= 1024 else { throw ComponentAdapterError.limit }
            return try value.components(separatedBy:",").map {
                try MailCompose.address($0.trimmingCharacters(in:CharacterSet(charactersIn:" ")))
            }
        }
        let subject = try GmailMCPScreen.text(input.field("subject"),limit:998)
        let body = try GmailMCPScreen.text(input.field("body"),limit:4096,multiline:true)
        guard !body.contains("\r") else { throw ComponentAdapterError.invalid }
        let mail = try Self(to:addresses(input.field("to")),cc:cc.isEmpty ? [] : addresses(cc),
                            bcc:[],subject:subject,body:body)
        _ = try GmailMCPCommand.save(id:nil,mail:mail).arguments()
        return mail
    }

    func preview(_ sender: String, operation: String, original: GmailAgentOriginal?) -> String {
        var lines = ["Gmail · " + operation, "From / 发件人: " + sender, "Reply-To / 回复地址: —",
                     "To / 收件人: " + to.joined(separator:", "), "Cc / 抄送: " + cc.joined(separator:", "),
                     "Bcc / 密送: —", "Attachments / 附件: 0", "Subject / 主题: " + subject]
        if operation == "forward" {
            lines.append("Includes the complete original below / 将转发下方原信全文")
        }
        lines += ["Body / 正文 ↓",body]
        if let original { lines += ["",original.preview] }
        return lines.joined(separator:"\n")
    }
}

extension GmailAgentReader {
    private func sender() async throws -> String {
        try await client.check()
        let account = try session.principal()
        let access = try await session.request.accountSecret(account,requiring:session.route.scopes)
        let info = try await GmailAgentOAuth.identity(access,transport:session.transport,beforeWrite:client.check)
        try await client.check()
        guard info["sub"] == .string(account.subject) else { throw ComponentAdapterError.denied }
        return try GmailAgentOAuth.address(info)
    }

    /// A server-side message ID changes when Gmail replaces a draft. Also
    /// commit to all visible fields so a reused ID cannot authorize an edit.
    private func draft(_ id: String, from: String, expected: CJ? = nil) async throws -> (mail:GmailMCPMail, stamp:String) {
        let row = try await client.call(.draft(id:id))
        guard row["sender"] == .string(from), row["labelIds"]?.strings.contains("DRAFT") == true,
              expected == nil || expected == row["messageId"],
              row["messageId"]?.stringValue != nil, let subject = row["subject"], let body = row["plaintextBody"]
        else { throw ComponentAdapterError.conflict }
        let fields: CJ = .object(["subject":subject,"body":body,
            "to":.string(row["toRecipients"]?.strings.joined(separator:",") ?? ""),
            "cc":.string(row["ccRecipients"]?.strings.joined(separator:",") ?? "")])
        return try (.proposal(fields),TaskBasis.fingerprint(row))
    }

    private func save(from: String) async throws -> CJ {
        let mail = try GmailMCPMail.proposal(input)
        try await client.confirm(mail.preview(from,operation:"draft",original:nil), saving:true, bodyBytes:mail.body.utf8.count)
        let command = GmailMCPCommand.save(id:nil,mail:mail)
        let response = try await client.call(command) {
            guard try await sender() == from else { throw ComponentAdapterError.conflict }
        }
        let id = try response.field("id")
        let saved = try await draft(id,from:from,expected:response["messageId"])
        guard try command.arguments() == GmailMCPCommand.save(id:nil,mail:saved.mail).arguments()
        else { throw ComponentAdapterError.unknown }
        return .object(["status":.string("verified"),"id":.string(try refs.issue("gmail-draft",id)),
                        "version":.string(try refs.issue("gmail-draft-version",saved.stamp))])
    }

    private struct Source: Sendable {
        let id: String
        let thread: String
        let original: GmailAgentOriginal
    }

    private func source() async throws -> Source? {
        if session.route.operation == "send" { return nil }
        let id = try refs.resolve("gmail-message",input.field("sourceID"))
        let version: Version = try refs.decode("gmail-version",input.field("sourceVersion"))
        let row = try await client.call(.message(id:id,body:false))
        guard try version.matches(row,digest:stamp(row)) else { throw ComponentAdapterError.conflict }
        let raw = try await client.call(.original(id:id))
        let original = try GmailAgentOriginal(raw.field("raw"))
        guard row["sender"] == .string(original.sender), row["subject"] == .string(original.subject)
        else { throw ComponentAdapterError.conflict }
        return try Source(id:id,thread:row.field("threadId"),original:original)
    }

    func write(task: UUID) async throws -> CJ {
        let operation = session.route.operation, request = session.request
        let from = try await sender()
        if operation == "draft" { return try await save(from:from) }
        let id = try refs.resolve("gmail-draft",input.field("id"))
        let version = try refs.resolve("gmail-draft-version",input.field("version"))
        let (mail, stamp) = try await draft(id,from:from)
        guard stamp == version else { throw ComponentAdapterError.conflict }
        let original = try await source()
        let command: GmailMCPCommand
        if let original {
            try original.original.validate(mail,forwarding:operation == "forward")
            let inherited = GmailMCPMail(to:mail.to,cc:mail.cc,bcc:[],subject:"",body:mail.body)
            command = operation == "reply" ? .reply(id:original.id,mail:inherited) : .forward(id:original.id,mail:inherited)
        } else {
            command = .send(mail:mail)
        }
        try await client.confirm(mail.preview(from,operation:operation,original:original?.original),
                                 saving:false, bodyBytes:mail.body.utf8.count)

        // The gateway has durably reserved this operation ID. In addition,
        // consume the one-turn draft across send/reply/forward, even on loss.
        try await request.store.update { state in
            guard let turn = state.context.mail[task], turn.active(task,in:state),
                  turn.permits(request.binding.id,operation:operation,input:input),
                  state.components.receipts[request.id]?["status"] == .string("dispatching")
            else { throw ComponentAdapterError.conflict }
            state.context.mail[task]?.gmailSubmission = request.id
        }
        // Also check after Google elicitation. Only the fully expanded
        // approved arguments are sent. Never submit the mutable draft by ID.
        let result = try await client.call(command) {
            guard try await sender() == from,
                  try await source()?.original.digest == original?.original.digest,
                  try await draft(id,from:from).stamp == version else { throw ComponentAdapterError.conflict }
        }
        let sent = try result.field("id")
        guard sent != original?.id, operation != "reply" || result["threadId"]?.stringValue == original?.thread else {
            throw ComponentAdapterError.unknown
        }
        let confirmation = try await client.call(.submitted(id:sent,mail:mail))
        guard confirmation["labelIds"]?.strings.contains("SENT") == true,
              confirmation["sender"] == .string(from), confirmation["subject"] == .string(mail.subject),
              confirmation["threadId"] == result["threadId"], result["threadId"] != nil else {
            throw ComponentAdapterError.unknown
        }
        // Gmail acknowledged a submission. This says nothing about delivery.
        return .object(["status":.string("accepted")])
    }
}
