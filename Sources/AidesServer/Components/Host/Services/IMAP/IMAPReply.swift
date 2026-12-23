import AidesCore
import Foundation

/// Carried inside the receiving account's sealed original. The digest covers
/// the full MIME representation, including same-size changes to body or files.
struct IMAPOriginalProof: Codable, Sendable {
    let id: UUID
    let lease: String
    let content: String
    let from: String
    let title: String
    let messageID: String?
}

extension ComponentInvocation {
    func mailLease(_ state: ServerState) throws -> String {
        guard case .page(let page) = source, let package = state.installed?[binding.component],
              let generation = package.generation else { throw ComponentAdapterError.denied }
        return try TaskBasis.fingerprint([generation.uuidString,package.digest ?? "",areaEpoch?.uuidString ?? "",
            TaskBasis.fingerprint(page),TaskBasis.fingerprint(state.components.settings[page.id]),
            TaskBasis.fingerprint(binding),state.agentGrant(binding,settings)])
    }
}

struct IMAPReply: Sendable {
    let reader: IMAPReader
    let ref: IMAPReference
    let origin: MailOrigin
    let proof: IMAPOriginalProof

    func summary() throws -> String {
        let account = try reader.session.principal()
        let endpoint = account.endpoint ?? "imaps://imap.mail.me.com:993"
        let header = proof.messageID.map { "\nIn-Reply-To / References: " + $0 } ?? ""
        return "IMAP · \(account.name) · \(account.subject) · \(endpoint)\n" +
            "UIDVALIDITY \(ref.validity) · UID \(ref.uid) · SHA-256 \(proof.content)" + header + "\n"
    }

    /// Only called after explicit approval to recheck the source and send.
    func verify() async throws {
        let bytes = try await reader.client.content(ref,version:origin.digest)
        guard ComponentAdapterHost.digest(bytes) == proof.content else { throw ComponentAdapterError.conflict }
    }
}

extension MailWriter {
    /// The UI supplies an explicit receiving View, a sender identity pin and
    /// an original pin. No account lookup by email, alias or server suffix.
    func reply(_ mail: MailCompose) async throws -> IMAPReply? {
        guard smtp, let source = mail.fields["source"], !source.isEmpty else { return nil }
        let request = session.request
        let parts = source.components(separatedBy:".")
        let sender = try session.principal()
        guard let parent = request.mailInvocation, case .page(let outgoing) = parent.source,
              outgoing.kind == .view, outgoing.projects.isEmpty, parent.binding.projects.isEmpty,
              sender.scopes.contains("mail.send"), mail.fields["from"] == sender.subject,
              parts.count == 4, parts[0] == "imap1", let pageID = UUID(uuidString:parts[1]),
              try refs.read("identity",parts[2]) as String == sender.subject
        else { throw ComponentAdapterError.denied }
        try await session.check()
        let state = await request.store.snapshot()
        let page = try state.activeBinding(pageID)
        let binding = try state.pageConnector(page)
        guard page.kind == .view, page.projects.isEmpty, binding.projects.isEmpty,
              page.component == request.binding.component, page.area == request.binding.area,
              binding.entry == (sender.declaration == "smtp" ? "imap" : "icloud"),
              let settings = state.components.settings[binding.id], let id = settings["connection"]?.uuid,
              let row = state.components.connections[id] else { throw ComponentAdapterError.denied }
        let receiver = try HostAccount.decode(row)
        guard receiver.subject == sender.subject, receiver.owner == sender.owner,
              receiver.workspace == sender.workspace, receiver.installation == sender.installation,
              receiver.entry == binding.entry, receiver.scopes.contains("mail.body")
        else { throw ComponentAdapterError.denied }
        let pins = try MailPins(scope:MailStorage.scope(receiver,binding:binding),device:request.device)
        let origin: MailOrigin = try pins.read("original",parts[3])
        guard let proof = origin.imap, proof.from == sender.subject,
              proof.title == (try TaskBasis.fingerprint(mail.fields["sourceTitle"] ?? "")),
              let data = Data(base64Encoded:origin.id) else { throw ComponentAdapterError.conflict }
        if session.route.operation == "send", state.components.mail?.submissions.values.contains(where: {
            $0.replyID == proof.id && $0.status != "rejected"
        }) == true { throw ComponentAdapterError.conflict }
        let ref = try JSONDecoder().decode(IMAPReference.self,from:data)
        let input: CJ = try .object(["id":.string(pins.seal("message",ref)),
            "version":.string(pins.seal("version",origin.digest)),"mode":.string(origin.mode),"from":.string(sender.subject)])
        let payload: CJ = .object(["area":.id(page.area),"binding":.id(page.id),"version":.int(page.version),
            "operation":.string("compose"),"input":input,"presentationVersion":parent.payload["presentationVersion"] ?? .null,
            "hostCapabilities":parent.payload["hostCapabilities"] ?? .null])
        let incoming = ComponentInvocation(device:request.device,source:.page(page),binding:binding,
            payload:payload,settings:settings,id:request.id,store:request.store,gateway:parent.gateway,
            host:request.host,areaEpoch:parent.areaEpoch,sendingPageID:outgoing.id)
        guard try incoming.mailLease(state) == proof.lease,
              let route = MailComposeService.routes.first(where:{ $0.profile == binding.entry && $0.operation == "compose" })
        else { throw ComponentAdapterError.denied }
        let read = try incoming.mailOriginalRequest(in:state,sending:request)
        var transport = session.transport
        #if DEBUG
        transport = request.testIncomingTransport ?? transport
        #endif
        let reader = try await IMAPReader(route.authorize(read,transport:transport))
        guard try reader.session.principal() == receiver else { throw ComponentAdapterError.denied }
        return IMAPReply(reader:reader,ref:ref,origin:origin,proof:proof)
    }
}
