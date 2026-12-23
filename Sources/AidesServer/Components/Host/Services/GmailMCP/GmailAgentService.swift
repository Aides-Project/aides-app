import AidesCore
import Foundation

enum GmailAgentService: ServiceAdapter {
    static var routes: [ServiceRoute] {
        guard let review = GmailAgentReview.installed, (try? review.validate()) != nil else { return [] }
        return operations
    }

    private static func route(_ name: String, _ extra: Set<String>, _ inputs: Set<String>,
                              _ action: String = "read") -> ServiceRoute {
        .init(profile:"gmailagent",operation:name,action:action,origin:GmailAgentOAuth.origin,
              endpoint:.specialized,methods:["oauth"],scopes:extra.union(["mail.agent","mail.list"]),
              callers:["agent"],inputs:inputs,requiresResource:false)
    }
    static let writing = [
        route("draft",["mail.draft"],["to","cc","subject","body"],"create"),
        route("send",["mail.draft","mail.send"],["id","version"],"send"),
        route("reply",["mail.draft","mail.send","mail.body"],["id","version","sourceID","sourceVersion"],"send"),
        route("forward",["mail.draft","mail.send","mail.body","mail.forward","mail.attachment"],
              ["id","version","sourceID","sourceVersion"],"send")
    ]
    static let operations = writing + [
        route("find",[],["folder","keyword","sender","after","before","unread","cursor"]),
        route("extract",["mail.body"],["id","version"]),
        route("change",["mail.organize"],["id","version","change"],"update"),
        route("trash",["mail.trash"],["id","version"],"update")
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        guard let review = GmailAgentReview.installed else { throw ComponentAdapterError.unavailable }
        return try await execute(session,review:review)
    }

    static func execute(_ session: ServiceSession, review: GmailAgentReview) async throws -> CJ {
        try review.validate()
        let request = session.request, account = try session.principal()
        let state = await request.store.snapshot()
        guard request.selector == nil, request.binding.entry == "gmailagent", account.entry == request.binding.entry,
              let receipt = state.components.receipts[request.id], receipt["source"] == .string("agent"),
              receipt["device"]?.uuid == request.device, receipt["binding"]?.uuid == request.binding.id,
              receipt["status"] == .string("dispatching"), let task = receipt["task"]?.uuid,
              state.context.mail[task]?.pending[request.id] != nil else { throw ComponentAdapterError.denied }
        let writing = Self.writing.contains { $0.operation == session.route.operation }
        if writing {
            guard state.context.mail[task]?.permits(request.binding.id,operation:session.route.operation,
                                                   input:request.input) == true else { throw ComponentAdapterError.conflict }
        }
        let address = ServiceApprovals.Address(request.store,task:task,device:request.device)
        let check: @Sendable () async throws -> Void = {
            try review.validate()
            try await session.check()
            let current = await request.store.snapshot()
            guard let turn = current.context.mail[task], turn.active(task,in:current),
                  turn.binding == request.binding.id, turn.pending[request.id] != nil,
                  current.context.requests[task]?.deviceID == request.device,
                  current.components.receipts[request.id]?["status"] == .string("dispatching")
            else { throw ComponentAdapterError.denied }
        }
        try await check()
        let config = GmailMCPConfiguration(pins:review.pins,reviewedAt:review.firstObtained,ask:{ form in
            let prompt = ServiceApprovalPrompt(id:form.id,operationID:form.operationID,
                provider:form.tool.hasPrefix("Aides · ") ? "Aides · Gmail" : "Google · Gmail",account:account.name,tool:form.tool,
                message:form.message,question:form.question,choices:form.choices.map {
                    .init(id:$0.id,label:$0.label,persistent:$0.id.hasSuffix("_ALWAYS"),denies:$0.id == "DENY_ONCE")
                },expiresAt:form.expiresAt)
            guard let decision = try await ServiceApprovals.shared.ask(prompt,at:address,check:check) else { return nil }
            let choice = decision.choice
            // Store only responder IDs and audit counts, never the service
            // question, answer, technical material or any message content.
            let accepted = prompt.choices.contains { $0.id == choice && !$0.denies }
            try await check()
            try await request.store.update { state in
                guard var fields = state.components.receipts[request.id]?.objectValue,
                      fields["status"] == .string("dispatching"), fields["task"]?.uuid == task,
                      state.context.mail[task]?.active(task,in:state) == true else { throw ComponentAdapterError.denied }
                try state.requirePairedDevice(decision.device)
                var responders = fields["serviceApprovers"]?.list ?? []
                // Keep every grantor for revocation, and the latest one last for the task summary.
                responders.removeAll { $0 == .id(decision.device) }
                responders.append(.id(decision.device))
                fields["serviceApprovers"] = .array(responders)
                let key = accepted ? "accepted" : "declined"
                var counts = fields["serviceApprovals"]?.objectValue ?? [:]
                counts[key] = .int((counts[key]?.intValue ?? 0) + 1)
                fields["serviceApprovals"] = .object(counts)
                state.components.receipts[request.id] = .object(fields)
            }
            return choice
        },quota:review.quota,lease:check)
        do {
            let reader = try await GmailAgentReader(session:session,refs:FastmailReferences(session),
                                                    client:GmailMCPClient.open(session,configuration:config))
            let output = try await writing ? reader.write(task:task) : reader.run()
            try await check()
            return output
        } catch GmailMCPError.rateLimited(let seconds) {
            guard !session.possibleMutation else { throw ComponentAdapterError.unknown }
            var fields: [String:CJ] = ["status":.string("rateLimited")]
            if let seconds { fields["retryAfter"] = .int(seconds) }
            if session.route.operation == "find" { fields["items"] = .array([]) }
            return .object(fields)
        } catch where writing && !session.possibleMutation {
            throw ComponentAdapterError.conflict
        } catch ComponentAdapterError.denied where !session.possibleMutation {
            // Definitive refusal before any effect must not become an
            // "unknown write" receipt. The gateway records conflicts as failed.
            throw ComponentAdapterError.conflict
        }
    }
}

struct GmailAgentReader: Sendable {
    let session: ServiceSession
    let refs: FastmailReferences
    let client: GmailMCPClient
    var input: CJ { session.request.input }

    // Gmail messages are immutable except for labels. Drafts are different
    // and never accepted. Bind the exact label set, including private labels,
    // without exposing any native identifier in the reference or version.
    struct Version: Codable {
        let digest: String
        let history: String?

        func matches(_ row: CJ, digest: String) -> Bool {
            self.digest == digest && (history == nil || history == row["historyId"]?.stringValue)
        }
    }

    func stamp(_ row: CJ) throws -> String {
        let fields = try [row.field("id"),row.field("threadId"),row.field("sender"),
                          row.field("date"),row["subject"]?.stringValue ?? ""]
        guard let labels = row["labelIds"]?.strings, !labels.contains("DRAFT") else {
            throw ComponentAdapterError.denied
        }
        return try TaskBasis.fingerprint([fields,labels.sorted()])
    }

    func find() async throws -> CJ {
        let filter = try GmailAgentQuery(input)
        let page = try await client.call(.search(query:filter.query,limit:5))
        var partial = page["partial"] == .bool(true) || page["nextPageToken"] != nil
        var matches = [CJ](), seen = Set<String>()
        for thread in page["threads"]?.list ?? [] {
            guard let item = thread["messages"]?.list.first, try filter.matches(item) else {
                partial = true
                continue
            }
            let id = try item.field("id")
            guard seen.insert(id).inserted else { throw ComponentAdapterError.conflict }
            let labels = Set(item["labelIds"]?.strings ?? [])
            let version = try refs.encode("gmail-version",Version(digest:stamp(item),history:item["historyId"]?.stringValue))
            matches.append(.object([
                "id":.string(try refs.issue("gmail-message",id)), "version":.string(version),
                "sender":.string(try item.field("sender")),"date":.string(try item.field("date")),
                "subject":item["subject"] ?? .string(""),"account":.string("Gmail"),
                "folder":.string(input["folder"]?.stringValue ?? ""),
                "unread":.bool(labels.contains("UNREAD")),"starred":.bool(labels.contains("STARRED"))
            ]))
        }
        return .object(["status":.string(partial ? "partial" : matches.isEmpty ? "empty" : "ok"),
                        "items":.array(matches)])
    }

    func run() async throws -> CJ {
        let operation = session.route.operation
        if operation == "find" { return try await find() }
        let id = try refs.resolve("gmail-message",input.field("id"))
        let version: Version = try refs.decode("gmail-version",input.field("version"))
        let original = try await client.call(.message(id:id,body:false))
        guard try version.matches(original,digest:stamp(original)) else { throw ComponentAdapterError.conflict }
        if operation == "extract" {
            let item = try await client.call(.message(id:id,body:true))
            guard try version.matches(item,digest:stamp(item)),
                  original["historyId"] == nil || item["historyId"] == original["historyId"] else { throw ComponentAdapterError.conflict }
            let body = try Data(item.field("plaintextBody").utf8)
            let plain = try ContentHost.plainText(body:body,mediaType:"text/plain")
            var bytes = plain.utf8.prefix(4096)
            while String(bytes:bytes,encoding:.utf8) == nil { bytes = bytes.dropLast() }
            let text = try GmailMCPScreen.text(String(decoding:bytes,as:UTF8.self),limit:4096,multiline:true)
            return .object(["status":.string(plain == text ? "ok" : "partial"),"text":.string(text)])
        }
        let command: GmailMCPCommand, label: String, present: Bool
        if operation == "trash" {
            command = .trash(id:id)
            (label,present) = ("TRASH",true)
        } else {
            guard operation == "change", let change = try GmailMCPChange(rawValue:input.field("change"))
            else { throw ComponentAdapterError.denied }
            command = .change(id:id,change:change)
            switch change {
            case .read: (label,present) = ("UNREAD",false)
            case .unread: (label,present) = ("UNREAD",true)
            case .star: (label,present) = ("STARRED",true)
            case .unstar: (label,present) = ("STARRED",false)
            case .archive: (label,present) = ("INBOX",false)
            case .restore: (label,present) = ("TRASH",false)
            }
        }
        guard original["labelIds"]?.strings.contains(label) != present else { throw ComponentAdapterError.conflict }
        let result = try await client.call(command)
        let updated = try await client.call(.message(id:id,body:false))
        guard updated["threadId"] == original["threadId"], updated["date"] == original["date"],
              updated["sender"] == original["sender"], updated["subject"] == original["subject"],
              updated["labelIds"]?.strings.contains(label) == present,
              result["labelIds"] == nil || result["labelIds"]?.strings.contains(label) == present
        else { throw ComponentAdapterError.unknown }
        return .object(["status":.string("verified")])
    }
}
