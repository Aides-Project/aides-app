import AidesCore
import CryptoKit
import Foundation

enum GmailService: ServiceAdapter {
    static func route(_ operation: String, _ scopes: Set<String>, _ keys: Set<String>,
                      action: String = "read") -> ServiceRoute {
        .init(profile:"gmail",operation:operation,action:action,origin:GmailOAuth.origin,
              endpoint:.official(GmailOAuth.origin + "/gmail/v1/users/me"),methods:["oauth"],scopes:scopes,
              callers:["view"],inputs:keys,requiresResource:false)
    }

    static let routes: [ServiceRoute] = [
        route("folders",["mail.list"],[]),
        route("inbox",["mail.list"],["folder","keyword","sender","after","before","unread","cursor"]),
        route("history",["mail.list"],["cursor"]),
        route("thread",["mail.list"],["id","version"]),
        route("open",["mail.body"],["id","version"]),
        route("change",["mail.organize"],["id","version","change","destination"],action:"update"),
        route("trash",["mail.trash"],["id","version"],action:"update"),
        route("folderrename",["mail.folderRename"],["id","version","name"],action:"update"),
        route("folderdelete",["mail.folderDelete"],["id","version"],action:"delete")
    ] + composeRoutes

    // A REST mailbox binding must not double as a script, arbitrary file
    // writer, storage, model action, or outbound bridge. Only list-style
    // data sources are eligible for automatic loading on a human's page.
    static func allows(_ op: CJ, account: CJ, automatic: Bool) -> Bool {
        guard account["entry"] == .string("gmail"), op["availability"] == .array([.string("view")]),
              account["declaration"] == .string("gmail"), account["origin"] == .string(GmailOAuth.origin),
              account["method"] == .string("oauth"), let execution = op["execution"],
              execution["adapter"] == .string("host"), let id = op["id"]?.stringValue else { return false }
        if execution["capability"] == .string("file") {
            return account["permissions"]?.strings.contains("mail.attachment") == true
                && op["connection"] == nil && op["resources"]?.strings == ["attachments"]
                && ((id == "filelist" && execution["action"] == .string("list")) ||
                    (id == "fileinspect" && execution["action"] == .string("read") && !automatic))
        }
        guard op["connection"] == .string("gmail") else { return false }
        if execution["capability"] == .string("account") { return id == "status" && execution["action"] == .string("status") }
        guard execution["capability"] == .string("service"),
              execution["profile"]?["id"] == .string("gmail"),
              (routes + GmailAttachmentService.routes).contains(where:{
                  $0.operation == id && execution["action"] == .string($0.action)
              }) else { return false }
        return !automatic || ["folders","inbox","localdrafts","identities"].contains(id)
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let mail = try GmailMail(session)
        do {
            if !["localdraft","localopen","localdrafts","attach"].contains(session.route.operation) {
                try await GmailBackoff.shared.check(mail.account.generation)
            }
            return try await execute(mail)
        } catch let issue as GmailRefusal {
            return try issue.result(session)
        } catch let error as ServiceTransportError where error == .connection || error == .timeout {
            return try GmailRefusal.unavailable.result(session)
        }
    }

    private static func execute(_ mail: GmailMail) async throws -> CJ {
        let session = mail.session
        if composeRoutes.contains(where:{ $0.operation == session.route.operation }) {
            return try await mail.composeAction()
        }
        guard session.request.selector == nil else { throw ComponentAdapterError.denied }
        switch session.route.operation {
        case "folders": return try await mail.folders()
        case "history": return try await mail.history()
        case "inbox": return try await mail.list()
        case "thread": return try await mail.thread()
        case "open": return try await mail.open()
        case "change","trash": return try await mail.change()
        case "folderrename","folderdelete": return try await mail.editLabel()
        default: throw ComponentAdapterError.denied
        }
    }
}

/// Purpose-bound, ephemeral references. No export, durable mailbox cache,
/// history projection, script, widget or model route uses these capabilities.
struct GmailMail: Sendable {
    private static let master = SymmetricKey(size:.bits256)
    private let key: SymmetricKey
    let session: ServiceSession
    let account: HostAccount
    let scope: String
    var input: CJ { session.request.input }

    init(_ session: ServiceSession) throws {
        self.session = session
        account = try session.principal()
        let request = session.request
        guard account.declaration == "gmail", account.entry == "gmail", account.origin == GmailOAuth.origin,
              account.method == "oauth", account.scopes.isSubset(of:GmailOAuth.permissions),
              request.profile == "gmail", request.caller == "view", request.mailBasis == nil,
              request.binding.entry == account.entry, request.binding.component == account.installation.uuidString,
              request.operation["availability"] == .array([.string("view")]),
              request.operation["connection"] == .string("gmail"), request.modelGateway == nil,
              request.localModel == nil, request.conditional == nil else { throw ComponentAdapterError.denied }
        scope = try MailStorage.scope(session)
        let info = try JSONEncoder().encode(["Gmail REST view v1",scope,request.device.uuidString])
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial:Self.master,info:info,outputByteCount:32)
    }

    func issue(_ kind: String, _ value: some Encodable) throws -> String {
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 3044, let box = try AES.GCM.seal(bytes,using:key,authenticating:Data(kind.utf8)).combined
        else { throw ComponentAdapterError.limit }
        return box.base64EncodedString()
    }

    func resolve<T: Decodable>(_ kind: String, _ token: String) throws -> T {
        guard token.utf8.count <= 4096, let data = Data(base64Encoded:token), data.base64EncodedString() == token,
              let box = try? AES.GCM.SealedBox(combined:data),
              let bytes = try? AES.GCM.open(box,using:key,authenticating:Data(kind.utf8)),
              let value = try? JSONDecoder().decode(T.self,from:bytes) else { throw ComponentAdapterError.denied }
        return value
    }

    func stamp(_ parts: [String]) throws -> String {
        let bytes = try JSONEncoder().encode(parts)
        return Data(HMAC<SHA256>.authenticationCode(for:bytes,using:key)).base64EncodedString()
    }

    static func remote(_ row: CJ, _ field: String = "id") throws -> String {
        let id = try row.field(field)
        guard id.wholeMatch(of:/[A-Za-z0-9_=-]{1,512}/) != nil else { throw ComponentAdapterError.invalid }
        return id
    }

    static func labels(_ row: CJ) throws -> Set<String> {
        guard row["labelIds"] != nil else { return [] }
        guard let labels = row["labelIds"]?.arrayValue, labels.count <= 500 else { throw ComponentAdapterError.invalid }
        return try Set(labels.map {
            guard let id = $0.stringValue, id.wholeMatch(of:/[A-Za-z0-9_-]{1,128}/) != nil
            else { throw ComponentAdapterError.invalid }
            return id
        })
    }

    func version(_ row: CJ) throws -> String {
        try stamp(["message",Self.remote(row),Self.remote(row,"threadId"),Self.remote(row,"historyId")] + Self.labels(row).sorted())
    }

    func get(_ path: [String], _ query: [URLQueryItem] = [], limit: Int = 2 << 20) async throws -> CJ {
        try await GmailBackoff.shared.check(account.generation)
        let response = try await checked(session.send(.get,path:path,query:query,limit:limit))
        if response.status == 404 { throw ComponentAdapterError.conflict }
        return try GmailOAuth.json(response)
    }

    static let metadata = [URLQueryItem(name:"format",value:"metadata")] +
        ["From","Subject"].map { URLQueryItem(name:"metadataHeaders",value:$0) }

    func message(_ id: String, full: Bool = false, pinned: String? = nil) async throws -> CJ {
        let query = full ? [URLQueryItem(name:"format",value:"full")] : Self.metadata
        let row = try await get(["messages",id],query,limit:full ? 4 << 20 : 128 << 10)
        guard try Self.remote(row) == id, try pinned == nil || version(row) == pinned
        else { throw ComponentAdapterError.conflict }
        return row
    }

    func selected(full: Bool = false) async throws -> CJ {
        let id: String = try resolve("message",input.field("id"))
        let pin = try input.field("version")
        if full { _ = try await message(id,pinned:pin) }
        return try await message(id,full:full,pinned:pin)
    }
}
