import AidesCore
import CryptoKit
import Foundation

/// Scope includes installation, account and binding generations. Human pins
/// are process-local. Model pins also expire with the approved task basis.
struct MailPins: Sendable {
    private static let master = SymmetricKey(size:.bits256)
    private let key: SymmetricKey

    init(_ session:ServiceSession) throws {
        let purpose = session.request.caller == "agent" ? try TaskBasis.fingerprint(session.request.mailBasis) : "view"
        try self.init(scope:MailStorage.scope(session),device:session.request.device,
                      purpose:purpose,caller:session.request.caller)
    }

    init(scope:String,device:UUID,purpose:String = "view",caller:String = "view") throws {
        let context = try JSONEncoder().encode(["imap-smtp-v1",scope,purpose,device.uuidString,caller])
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial:Self.master,info:context,outputByteCount:32)
    }

    func seal(_ kind:String, _ value:some Encodable) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 3000,
              let bytes = try AES.GCM.seal(data,using:key,authenticating:Data(kind.utf8)).combined else {
            throw ComponentAdapterError.limit
        }
        return bytes.base64EncodedString()
    }

    func read<T:Decodable>(_ kind:String, _ token:String) throws -> T {
        guard token.utf8.count <= 4096, let data = Data(base64Encoded:token), data.base64EncodedString() == token,
              let box = try? AES.GCM.SealedBox(combined:data),
              let bytes = try? AES.GCM.open(box,using:key,authenticating:Data(kind.utf8)),
              let value = try? JSONDecoder().decode(T.self,from:bytes) else { throw ComponentAdapterError.denied }
        return value
    }
}

enum IMAPService: ServiceAdapter {
    static let providers = ["icloud":"https://imap.mail.me.com","imap":"https://imap.invalid"]

    static let routes:[ServiceRoute] = providers.flatMap { profile, origin -> [ServiceRoute] in
        func route(_ operation:String,_ scopes:Set<String>,_ fields:Set<String>, _ action:String = "read",
                   _ callers:Set<String> = ["view"]) -> ServiceRoute {
            .init(profile:profile,operation:operation,action:action,origin:origin,endpoint:.specialized,
                  methods:["appPassword"],scopes:scopes,callers:callers,inputs:fields,requiresResource:false)
        }
        let query:Set<String> = ["folder","keyword","sender","after","before","unread","cursor"]
        let selected:Set<String> = ["id","version"]
        return [
            route("folders",["mail.list"],[]),
            route("inbox",["mail.list"],query),
            route("thread",["mail.list"],selected),
            route("open",["mail.body"],selected),
            route("find",["mail.list","mail.agent"],query,"read",["agent"]),
            route("extract",["mail.body","mail.agent"],selected,"read",["agent"]),
            route("change",["mail.organize"],selected.union(["change","destination"]),"update",["agent","view"]),
            route("trash",["mail.trash"],selected,"update",["agent","view"]),
            route("refresh",["mail.list","mail.sync"],[],"refresh",["automation"]),
            route("snapshot",["mail.list","mail.sync"],[],"read",["widget"])
        ]
    }

    static func execute(_ session:ServiceSession) async throws -> CJ {
        let reader = try IMAPReader(session)
        do {
            switch session.route.operation {
            case "folders": return try await reader.folders()
            case "inbox","find": return try await reader.page()
            case "thread": return try await reader.thread()
            case "open","extract": return try await reader.open()
            case "change","trash": return try await reader.change()
            case "refresh","snapshot": return try await reader.sync()
            default: throw ComponentAdapterError.denied
            }
        } catch ComponentAdapterError.unavailable where !session.possibleMutation &&
                ["thread","open","change","trash"].contains(session.route.operation) {
            var fields:[String:CJ] = ["status":.string("unsupported"),
                "reason":.string("Mailbox capability, folder role or supported message format unavailable.")]
            if session.route.operation == "thread" { fields["items"] = .array([]) }
            return .object(fields)
        }
    }
}

struct IMAPReader: Sendable {
    let session: ServiceSession
    let client: IMAPClient
    let refs: MailPins
    var input:CJ { session.request.input }
    var agent:Bool { session.request.caller == "agent" }

    init(_ session:ServiceSession) throws {
        self.session = session
        client = try IMAPClient(session)
        refs = try MailPins(session)
    }

    private func displayFolder(_ name:String) -> String {
        FastmailReader.display((try? IMAPFolder.decode(name)) ?? name,limit:1024)
    }

    func folders() async throws -> CJ {
        let boxes = try await client.folders()
        guard boxes.count <= 500 else { throw ComponentAdapterError.limit }
        let items = try boxes.map { box -> CJ in
            var fields:[String:CJ] = ["id":.string(try refs.seal("folder",box.name)),
                "name":.string(FastmailReader.display(box.displayName,limit:1024)), "kind":.string("folder")]
            if let role = box.role { fields["role"] = .string(role) }
            return .object(fields)
        }
        return .object(["status":.string(items.isEmpty ? "empty":"ok"),"items":.array(items)])
    }

    func pin(_ message:IMAPMessage) throws -> [String:CJ] {
        ["id":.string(try refs.seal("message",message.ref)),
         "version":.string(try refs.seal("version",message.version))]
    }

    func selected() throws -> (IMAPReference,String) {
        try (refs.read("message",input.field("id")),refs.read("version",input.field("version")))
    }

    private func rows(_ messages:[IMAPMessage],next:String? = nil,partial:Bool = false) throws -> CJ {
        let items = try messages.map { message -> CJ in
            let head = try MailHeaders(message.headers)
            var row = try pin(message)
            try WorkspaceMailIndex.current?.record(row: .object(row), object: TaskBasis.fingerprint(message.ref),
                                                   revision: message.version)
            row["account"] = .string(FastmailReader.display(try session.principal().name))
            row["date"] = .string(ISO8601DateFormatter().string(from:message.date))
            row["sender"] = .string(FastmailReader.display(MailHeaders.decoded(head["from"]),limit:agent ? 128:512))
            row["subject"] = .string(FastmailReader.display(MailHeaders.decoded(head["subject"]),limit:agent ? 256:1024))
            row["folder"] = .string(displayFolder(message.ref.folder))
            row["unread"] = .bool(!message.seen)
            row["starred"] = .bool(message.starred)
            return .object(row)
        }
        var result:[String:CJ] = ["status":.string(partial ? "partial" : items.isEmpty ? "empty":"ok"),
                                  "items":.array(items)]
        if let next { result["next"] = .string(next) }
        return .object(result)
    }

    private struct Cursor: Codable {
        let query:String
        let validity:UInt32
        let next:UInt32
    }

    func page() async throws -> CJ {
        func value(_ key:String) -> String? { input[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
        let folder:String = try value("folder").map { try refs.read("folder",$0) } ?? "INBOX"
        let unread = input["unread"] == .bool(true)
        let query = try TaskBasis.fingerprint([folder,value("sender"),value("keyword"),value("after"),value("before"),String(unread)])
        let cursor:Cursor? = try value("cursor").map { try refs.read("cursor",$0) }
        guard cursor == nil || cursor?.query == query && !agent else { throw ComponentAdapterError.conflict }
        let result = try await client.page(folder:folder,validity:cursor?.validity,beforeUID:cursor?.next,
            unread:unread,sender:value("sender"),keyword:value("keyword"),after:value("after"),before:value("before"),
            limit:agent ? 5:50)
        let next = try result.next.map { try refs.seal("cursor",Cursor(query:query,validity:result.validity,next:$0)) }
        return try rows(result.messages,next:agent ? nil:next,partial:agent && next != nil)
    }

    func thread() async throws -> CJ {
        let (ref,version) = try selected()
        return try await rows(client.thread(ref,version:version))
    }

    func open() async throws -> CJ {
        let (ref,version) = try selected()
        let mime = try await MailMIME(client.content(ref,version:version))
        let (bytes,type) = try mime.body()
        if agent {
            let text = try ContentHost.plainText(body:bytes,mediaType:type)
            var part = String(decoding:text.utf8.prefix(4096),as:UTF8.self)
            while part.utf8.count > 4096 { part.removeLast() }
            return .object(["status":.string(part == text ? "ok":"partial"),"text":.string(part)])
        }
        let title = FastmailReader.display(MailHeaders.decoded(mime.headers["subject"]))
        let preview = try await ContentHost.preview(session.request,source:session.principal().name,
                                                    body:bytes,mediaType:type)
        return .object(["status":.string("ok"),"title":.string(title),"contentPreview":preview])
    }

    func role(_ role:String) async throws -> String {
        let matches = try await client.folders().filter { $0.role == role }
        guard matches.count == 1 else { throw ComponentAdapterError.unavailable }
        return matches[0].name
    }

    func change() async throws -> CJ {
        let (ref,version) = try selected()
        let change = try session.route.operation == "trash" ? "trash":input.field("change")
        guard change == "move" ? !agent : input["destination"] == nil else { throw ComponentAdapterError.denied }
        let item:IMAPMessage
        switch change {
        case "read","unread","star","unstar":
            item = try await client.setFlag(ref,version:version,flag:["star","unstar"].contains(change) ? .starred:.seen,
                                            enabled:["star","read"].contains(change))
        case "archive","restore","move","trash":
            if change == "restore", ref.folder != (try await role("trash")) { throw ComponentAdapterError.denied }
            let destination:String
            if change == "move" { destination = try refs.read("folder",input.field("destination")) }
            else { destination = try await role(change == "restore" ? "inbox":change) }
            item = try await client.move(ref,version:version,destination:destination)
        default: throw ComponentAdapterError.denied
        }
        var result = try pin(item)
        result["status"] = .string("verified")
        result["folder"] = .string(displayFolder(item.ref.folder))
        result["starred"] = .bool(item.starred)
        result["unread"] = .bool(!item.seen)
        return .object(result)
    }

    static let syncVersion = "imap-inbox-count-v1"

    func sync() async throws -> CJ {
        let version = Self.syncVersion
        if session.route.operation == "snapshot" {
            guard let snapshot = try await session.cachedSync(operation:"refresh",input:.object([:]),queryVersion:version),
                  var fields = snapshot.result.objectValue else { return .object(["status":.string("empty")]) }
            fields["stale"] = .bool(snapshot.stale)
            return .object(fields)
        }
        return try await session.sync(queryVersion:version) { _ in
            if let plan = try await MailStatistics.plan(session) {
                let rows = try await client.connected { try await $0.inboxStatistics(plan) }
                return .page(rows,next:nil,baseline:nil)
            }
            return try await .page([.upsert("inbox",.int(client.unread(folder:"INBOX")))],next:nil,baseline:nil)
        } project: { rows in
            guard let count = rows["inbox"] else { throw ComponentAdapterError.invalid }
            return .object(["status":.string("ok"),"unread":count,
                            "updated":.string(ISO8601DateFormatter().string(from:.now))])
        }
    }
}
