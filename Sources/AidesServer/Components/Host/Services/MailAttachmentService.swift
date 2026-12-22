import AidesCore
import Foundation
import UniformTypeIdentifiers

/// The provider's opaque pin identifies the exact remote resource. Seal an
/// additional, short-lived approval description over that pin so that the
/// user can review a save without fetching bytes (or trusting page fields).
struct MailAttachmentTicket: Codable, Sendable {
    let selection: String
    let name: String
    let size: Int
    let digest: String
    let issued: Date

    #if DEBUG
    @TaskLocal static var testTime: Date?
    #endif

    static var now: Date {
        #if DEBUG
        if let testTime { return testTime }
        #endif
        return .now
    }

    func check() throws {
        guard (0..<600).contains(Self.now.timeIntervalSince(issued)) else { throw ComponentAdapterError.denied }
    }

    private static func selection(_ session: ServiceSession, pin: String) async throws -> String {
        let request = session.request
        let state = await request.store.snapshot()
        guard let package = state.installed?[request.binding.component], let generation = package.generation,
              try TaskBasis.fingerprint(state.activeBinding(request.binding.id)) == TaskBasis.fingerprint(request.binding),
              let target = request.target, target == state.devices?.host else { throw ComponentAdapterError.denied }
        // MailPins already binds workspace, device, account, binding version,
        // generation and caller. Also invalidate on a package or Area change.
        return try TaskBasis.fingerprint([generation.uuidString,package.manifest.version,package.digest ?? "",
            state.components.areaEpochs?[request.binding.area]?.uuidString ?? "",target.uuidString,
            session.route.profile,request.input.field("id"),request.input.field("version"),pin])
    }

    static func issue(_ rows: CJ, session: ServiceSession) async throws -> CJ {
        guard let items = rows["items"]?.arrayValue, items.count <= 5 else { throw ComponentAdapterError.limit }
        let pins = try MailPins(session)
        var results = [CJ](), total = 0
        for item in items {
            let name = try ContentPartBudget.attachmentName(item.field("name"))
            let pin = try item.field("attachment"), digest = try item.field("digest")
            guard let size = item["size"]?.intValue, (0...((8 << 20) - total)).contains(size),
                  name.utf8.count <= 255, digest.wholeMatch(of:/[0-9a-f]{64}/) != nil,
                  (1...4096).contains(pin.utf8.count) else { throw ComponentAdapterError.limit }
            total += size
            let ticket = try await Self(selection:selection(session,pin:pin),name:name,size:size,digest:digest,issued:now)
            let token = try pins.seal("inbound-v1",ticket) + "." + pin
            results.append(.object(["attachment":.string(token),"name":.string(name),
                                    "size":.int(size),"digest":.string(digest)]))
        }
        return .object(["status":.string(items.isEmpty ? "empty" : "ok"),"items":.array(results)])
    }

    static func open(_ session: ServiceSession) async throws -> (Self,String) {
        let token = try session.request.input.field("attachment")
        guard token.utf8.count <= 8192, let split = token.firstIndex(of:".") else { throw ComponentAdapterError.denied }
        let pin = String(token[token.index(after:split)...])
        let ticket: Self = try MailPins(session).read("inbound-v1",String(token[..<split]))
        try ticket.check()
        guard try await selection(session,pin:pin) == ticket.selection else { throw ComponentAdapterError.denied }
        return (ticket,pin)
    }
}

enum MailAttachmentService: ServiceAdapter {
    static let operations: Set<String> = ["attachments","attachmentpreview","attachmentsave"]
    static let routes: [ServiceRoute] = makeRoutes(for: FastmailService.routes + OutlookService.routes + IMAPService.routes)

    /// Reuse each trusted provider's endpoint and authentication policy.
    /// Gmail routes are registered separately, behind the REST review gate.
    static func makeRoutes(for providers:[ServiceRoute]) -> [ServiceRoute] {
        providers.filter { $0.operation == "open" }.flatMap { base -> [ServiceRoute] in
            operations.sorted().map { operation in
                let save = operation == "attachmentsave"
                var keys: Set<String> = ["id","version"]
                if operation != "attachments" { keys.insert("attachment") }
                if save { keys.formUnion(["resource","directory"]) }
                if operation == "attachmentpreview" { keys.insert("page") }
                return ServiceRoute(profile:base.profile,operation:operation,action:save ? "create":"read",
                    origin:base.origin,endpoint:base.endpoint,methods:base.methods,scopes:["mail.attachment"],
                    callers:["view"],inputs:keys,requiresResource:save)
            }
        }
    }

    static func validate(_ session: ServiceSession) async throws {
        try await session.check()
        let request = session.request, route = session.route
        let account = try session.principal()
        let save = route.operation == "attachmentsave"
        guard request.caller == "view", request.localModel == nil, request.mailBasis == nil, request.conditional == nil,
              account.declaration == route.profile, account.entry == route.profile, !account.expired,
              account.scopes.contains("mail.attachment"), route.scopes == ["mail.attachment"],
              route.action == (save ? "create":"read"), request.action == route.action, route.requiresResource == save,
              request.operation["id"] == .string(route.operation), request.profile == route.profile,
              request.selector == (save ? "attachments":nil),
              !save || request.input["resource"] == .string("attachments") &&
                request.operation["resources"]?.strings == ["attachments"],
              request.input["version"]?.stringValue?.isEmpty == false,
              request.input["id"]?.stringValue?.isEmpty == false else { throw ComponentAdapterError.denied }
    }

    private static func fastmail(_ session: ServiceSession) async throws -> FastmailReader {
        try await FastmailReader(session:session,refs:FastmailReferences(session),client:JMAPClient.open(session))
    }

    private static func rows(_ session:ServiceSession) async throws -> CJ {
        switch session.route.profile {
        case "fastmail": try await fastmail(session).attachmentRows()
        case "outlook": try await OutlookService.attachmentRows(session)
        case "gmail": try await GmailService.attachmentRows(session)
        case "icloud","imap": try await IMAPService.attachmentRows(session)
        default: throw ComponentAdapterError.denied
        }
    }

    private static func bytes(_ session:ServiceSession) async throws -> (name:String,data:Data) {
        switch session.route.profile {
        case "fastmail": try await fastmail(session).attachmentBytes()
        case "outlook": try await OutlookService.attachmentBytes(session)
        case "gmail": try await GmailService.attachmentBytes(session)
        case "icloud","imap": try await IMAPService.attachmentBytes(session)
        default: throw ComponentAdapterError.denied
        }
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        try await validate(session)
        if session.route.operation == "attachments" {
            return try await MailAttachmentTicket.issue(rows(session),session:session)
        }
        let request = session.request
        let (ticket,pin) = try await MailAttachmentTicket.open(session)
        let save = session.route.operation == "attachmentsave"
        if save { _ = try await target(session,ticket:ticket) }
        guard save || session.route.operation == "attachmentpreview" &&
                request.operation["output"]?["properties"]?["preview"]?["type"] == .string("object"),
              let page = (request.input["page"] ?? .int(1)).intValue, page > 0 else { throw ComponentAdapterError.invalid }
        var input = request.input.objectValue ?? [:]
        input["attachment"] = .string(pin)
        let remote = derived(session,input:.object(input),ticket:ticket)
        let reader = try await session.route.authorize(remote,transport:session.transport)
        let file = try await bytes(reader)
        try await remote.check()
        guard file.data.count == ticket.size, file.name.utf8.elementsEqual(ticket.name.utf8),
              ComponentAdapterHost.digest(file.data) == ticket.digest else { throw ComponentAdapterError.conflict }
        if save { return try await create(session,ticket:ticket,data:file.data) }
        let preview = try await FilePreviewHost.project(name:file.name,page:page,token:"inline",check:remote.check) { limit in
            guard file.data.count <= limit else { throw ComponentAdapterError.limit }
            return file.data
        }
        try await remote.check()
        let type = UTType(filenameExtension:(file.name as NSString).pathExtension)?.preferredMIMEType
        return .object(["name":.string(file.name),"kind":.string("staged"),"size":.int(ticket.size),
                        "mediaType":.string(type ?? "application/octet-stream"),"preview":preview])
    }
}

enum GmailAttachmentService: ServiceAdapter {
    static let routes = MailAttachmentService.makeRoutes(for:GmailService.routes)
    static func execute(_ session: ServiceSession) async throws -> CJ {
        try await MailAttachmentService.execute(session)
    }
}
