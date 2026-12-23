import AidesCore
import Foundation

enum FastmailComposeService: ServiceAdapter {
    private static func route(_ name: String, _ scope: String, _ keys: Set<String>, action: String = "read") -> ServiceRoute {
        var route = FastmailService.route(name, [scope], keys, action: action)
        if ["draft","send","reopen"].contains(name) {
            route.optionalScopes = ["mail.attachment","mail.body"]
        }
        if name == "attach" { route.requiresResource = true }
        return route
    }

    static let routes: [ServiceRoute] = [
        route("localdraft", "mail.draft", MailCompose.keys.union(["local","revision"]), action:"create"),
        route("localdrafts", "mail.draft", []),
        route("localopen", "mail.draft", ["local","revision"]),
        route("identities", "mail.send", []),
        route("compose", "mail.body", ["id","version","mode","from"]),
        route("attach", "mail.attachment", ["resource","handle","name","digest"], action:"create"),
        route("draft", "mail.draft", MailCompose.keys, action:"create"),
        route("reopen", "mail.draft", ["id","version"]),
        route("send", "mail.send", MailCompose.keys.union(["identity","id","version"]), action:"send"),
        route("reconcile", "mail.send", ["operation"])
    ]

    /// Expand only host-issued metadata. No network access or mutation
    /// before the gateway seals the exact payload for human approval.
    static func review(_ request: HostRequest) async throws -> String? {
        guard request.profile == "fastmail", request.capability == "service",
              let route = routes.first(where: { $0.operation == request.operation["id"]?.text }),
              ["draft","send","localdraft"].contains(route.operation) else { return nil }
        let session = try await route.authorize(request, transport:.init())
        let sending = route.operation == "send", local = route.operation == "localdraft"
        let message = try MailCompose(request.input, sending:sending, local:local)
        if local {
            return "LOCAL DRAFT ONLY\n" + String(decoding:try JSONEncoder.sortedComponent(.object(message.json)), as:UTF8.self)
        }
        let refs = try FastmailReferences(session)
        let identity: String?
        if sending {
            let pin: MailIdentity = try refs.decode("identity", request.input.field("identity"))
            guard pin.address == message.fields["from"] else { throw ComponentAdapterError.conflict }
            identity = pin.address + " · " + pin.id
        } else { identity = nil }
        let files: [MailAttachment] = try message.attachments.map { try refs.decode("attachment", $0) }
        return try message.review(identity:identity, files:files)
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let operation = session.route.operation
        guard session.request.caller == "view", try session.principal().declaration == "fastmail",
              operation == "attach" ? session.request.selector == "attachments" : session.request.selector == nil
        else { throw ComponentAdapterError.denied }
        if ["localdraft","localdrafts","localopen"].contains(operation) { return try await MailStorage.offline(session) }
        let reader = try await FastmailReader(session:session, refs:FastmailReferences(session), client:JMAPClient.open(session))
        switch operation {
        case "identities": return try await reader.identities()
        case "compose": return try await reader.compose()
        case "attach": return try await reader.attach()
        case "draft": return try await reader.saveDraft()
        case "reopen": return try await reader.reopen()
        case "send": return try await reader.submit()
        case "reconcile": return try await reader.reconcile()
        default: throw ComponentAdapterError.denied
        }
    }
}

extension FastmailReferences {
    func encode(_ kind: String, _ pin: some Encodable) throws -> String {
        try issue(kind, String(decoding:JSONEncoder.sortedComponent(CJ.encoding(pin)), as:UTF8.self))
    }

    func decode<T: Decodable>(_ kind: String, _ token: String) throws -> T {
        try JSONDecoder().decode(T.self, from:Data(resolve(kind,token).utf8))
    }
}

struct MailIdentity: Codable, Sendable {
    let id: String
    let address: String
    let digest: String
}

struct MailOrigin: Codable, Sendable {
    let id: String
    let mode: String
    let digest: String
    var imap: IMAPOriginalProof?
}
