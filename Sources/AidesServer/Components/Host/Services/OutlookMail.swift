import AidesCore
import CryptoKit
import Foundation

/// A process-local capability, never a portable mailbox identifier. A new
/// binding, grant, caller, device or model destination invalidates old tokens.
struct OutlookMail: Sendable {
    static let revision = "id,changeKey,parentFolderId,isDraft"
    static let summary = revision + ",conversationId,subject,from,receivedDateTime,isRead,flag"
    static let prefer = OutlookOAuth.prefer
    private static let master = SymmetricKey(size:.bits256)
    private let key: SymmetricKey
    let session: ServiceSession
    let account: HostAccount
    var input: CJ { session.request.input }
    let scope: String

    init(_ session: ServiceSession) throws {
        self.session = session
        account = try session.principal()
        let request = session.request
        guard account.declaration == "outlook", account.entry == "outlook", account.origin == OutlookOAuth.origin,
              account.method == "oauth", request.profile == "outlook" else { throw ComponentAdapterError.denied }
        var purpose = ""
        if request.caller == "agent" {
            guard let basis = request.mailBasis else { throw ComponentAdapterError.denied }
            purpose = try TaskBasis.fingerprint(basis)
            guard let local = request.localModel, account.scopes.contains("mail.agent"),
                  account.scopes.contains(local ? "mail.local" : "mail.cloud") else { throw ComponentAdapterError.denied }
        }
        scope = try MailStorage.scope(session)
        let context = try JSONEncoder().encode(["Graph v1", scope, request.device.uuidString, request.caller, purpose,
                                                 request.localModel == true ? "local" : "other"])
        key = HKDF<SHA256>.deriveKey(inputKeyMaterial:Self.master,info:context,outputByteCount:32)
    }

    func issue(_ kind: String, _ value: some Encodable) throws -> String {
        let bytes = try JSONEncoder().encode(value)
        guard bytes.count <= 3044, let sealed = try AES.GCM.seal(bytes,using:key,authenticating:Data(kind.utf8)).combined
        else { throw ComponentAdapterError.limit }
        return sealed.base64EncodedString()
    }

    func resolve<T: Decodable>(_ kind: String, _ token: String) throws -> T {
        guard token.utf8.count <= 4096, let data = Data(base64Encoded:token), data.base64EncodedString() == token,
              let box = try? AES.GCM.SealedBox(combined:data),
              let bytes = try? AES.GCM.open(box,using:key,authenticating:Data(kind.utf8)),
              let value = try? JSONDecoder().decode(T.self,from:bytes) else { throw ComponentAdapterError.denied }
        return value
    }

    static func remote(_ row: CJ, _ field: String = "id") throws -> String {
        let id = try row.field(field)
        guard id.wholeMatch(of:/[A-Za-z0-9_+=-]{1,512}/) != nil else { throw ComponentAdapterError.invalid }
        return id
    }

    func version(_ row: CJ) throws -> String {
        guard let draft = row["isDraft"]?.boolValue else { throw ComponentAdapterError.invalid }
        let data = try JSONEncoder().encode([Self.remote(row), Self.remote(row,"parentFolderId"),
                                              row.field("changeKey"),String(draft)])
        return Data(HMAC<SHA256>.authenticationCode(for:data,using:key)).base64EncodedString()
    }

    func get(_ path: [String], _ fields: String, limit: Int = 2 << 20, textBody: Bool = false) async throws -> CJ {
        // Graph defaults to HTML. Draft and sent-item verification compares
        // the approved plain text, while original messages keep their format.
        var headers = Self.prefer
        if textBody { headers["Prefer"]?.append(#", outlook.body-content-type="text""#) }
        let response = try await session.send(.get,path:["me"] + path,query:[.init(name:"$select",value:fields)],
                                              headers:headers,limit:limit)
        if response.status == 404 { throw ComponentAdapterError.conflict }
        return try OutlookOAuth.json(response)
    }

    func message(_ id: String, fields: String = revision, pinned: CJ? = nil, textBody: Bool = false) async throws -> CJ {
        let row = try await get(["messages",id],fields,textBody:textBody)
        guard try Self.remote(row) == id, try pinned == nil || pinned == .string(version(row))
        else { throw ComponentAdapterError.conflict }
        return row
    }

    func selected(_ fields: String = revision, textBody: Bool = false) async throws -> CJ {
        let id: String = try resolve("message",input.field("id"))
        let pin = try input.field("version")
        return try await message(id,fields:fields,pinned:.string(pin),textBody:textBody)
    }

    /// Next pages must retain the exact resource and the entire original
    /// query. In particular a list must never turn into a body/attachment read.
    static func validPage(_ items: [URLQueryItem], _ query: [URLQueryItem]) -> Bool {
        let cursor = items.filter { ["$skip","$skiptoken"].contains($0.name) }
        guard cursor.count == 1, let value = cursor[0].value, !value.isEmpty,
              cursor[0].name != "$skip" || (Int(value) ?? 0) > 0,
              items.count == query.count + 1, Set(items.map(\.name)).count == items.count else { return false }
        return query.allSatisfy { original in items.contains {
            $0.name == original.name && ($0.value ?? "").utf8.elementsEqual((original.value ?? "").utf8)
        }}
    }

    static func rows(_ page: CJ, max: Int) throws -> [CJ] {
        guard let rows = page["value"]?.arrayValue, rows.count <= max,
              try Set(rows.map { try remote($0) }).count == rows.count else { throw ComponentAdapterError.invalid }
        return rows
    }

    func directory() async throws -> [CJ] {
        // Use the visible tree, not localized folder names, for membership.
        var collected = [CJ](), pending = [["me","mailFolders"]], seen = Set<String>()
        let query = [URLQueryItem(name:"$select",value:"id,displayName,unreadItemCount,childFolderCount,isHidden"),
                     URLQueryItem(name:"$top",value:"100")]
        var count = 0
        while let path = pending.popLast() {
            let initial = try session.endpoint().url(segments:path,query:query)
            var pages = ServicePagination(initial:initial)
            var next: String?
            repeat {
                count += 1
                guard count <= 24 else { throw ComponentAdapterError.limit }
                let response: ServiceResponse
                if let next {
                    response = try await session.next(next,pages:&pages,headers:Self.prefer) { Self.validPage($0,query) }
                } else {
                    response = try await session.send(.get,path:path,query:query,headers:Self.prefer)
                }
                let page = try OutlookOAuth.json(response)
                for row in try Self.rows(page,max:100) {
                    let id = try Self.remote(row)
                    guard seen.insert(id).inserted, seen.count <= 500, row["isHidden"] == .bool(false),
                          let children = row["childFolderCount"]?.intValue, children >= 0 else { throw ComponentAdapterError.conflict }
                    collected.append(row)
                    if children > 0 { pending.append(["me","mailFolders",id,"childFolders"]) }
                }
                next = try page["@odata.nextLink"].map { _ in try page.field("@odata.nextLink") }
            } while next != nil
        }
        return collected
    }

    func folder(_ role: String) async throws -> String {
        try await Self.remote(get(["mailFolders",role],"id"))
    }

    static func display(_ text: String?) -> String {
        let bounded = String((text ?? "").unicodeScalars.prefix(512))
        return ComponentContentText.safe(bounded,multiline:false) ? bounded : "…"
    }

    func folders() async throws -> CJ {
        let rows = try await directory().map { box -> CJ in
            let id = try Self.remote(box)
            guard let unread = box["unreadItemCount"]?.intValue, unread >= 0 else { throw ComponentAdapterError.invalid }
            return try .object(["id":.string(issue("folder",id)), "kind":.string("folder"),
                                "name":.string(Self.display(box.field("displayName"))),"unread":.int(unread)])
        }
        return .object(["status":.string(rows.isEmpty ? "empty" : "ok"), "items":.array(rows)])
    }

    func filter() throws -> String {
        var clauses = [String]()
        for (key,value) in input.objectValue ?? [:] {
            if key == "unread" {
                guard let unread = value.boolValue else { throw ComponentAdapterError.invalid }
                if unread { clauses.append("isRead eq false") }
                continue
            }
            guard let text = value.stringValue else { throw ComponentAdapterError.invalid }
            if text.isEmpty { continue }
            switch key {
            case "keyword","sender":
                guard text.utf8.count <= 256, ComponentContentText.safe(text,multiline:false),
                      !text.trimmingCharacters(in:.whitespaces).isEmpty else { throw ComponentAdapterError.invalid }
                let field = key == "keyword" ? "subject" : "from/emailAddress/address"
                clauses.append("contains(" + field + ",'" + text.replacingOccurrences(of:"'",with:"''") + "')")
            case "before","after":
                let parser = ISO8601DateFormatter(), date = text + "T00:00:00Z"
                guard let parsed = parser.date(from:date), parser.string(from:parsed) == date else { throw ComponentAdapterError.invalid }
                clauses.append("receivedDateTime " + (key == "after" ? "ge " : "lt ") + date)
            case "folder","cursor": break
            default: throw ComponentAdapterError.invalid
            }
        }
        if let after = input["after"]?.stringValue, let before = input["before"]?.stringValue,
           !before.isEmpty, after >= before { throw ComponentAdapterError.invalid }
        if session.request.caller == "agent", clauses.isEmpty { throw ComponentAdapterError.denied }
        return clauses.sorted().joined(separator:" and ")
    }

    func list(thread: Bool = false) async throws -> CJ {
        let boxes = try await directory()
        let threadID: String?, box: String?, filter: String, path: [String]
        if thread {
            let row = try await selected(Self.summary)
            let id = try Self.remote(row,"conversationId")
            threadID = id
            box = nil
            filter = "conversationId eq '" + id + "'"
            path = ["me","messages"]
        } else {
            threadID = nil
            filter = try self.filter()
            let folderID: String
            if let token = input["folder"]?.stringValue, !token.isEmpty { folderID = try resolve("folder",token) }
            else { folderID = try await folder("inbox") }
            guard boxes.contains(where:{ $0["id"] == .string(folderID) }) else { throw ComponentAdapterError.conflict }
            box = folderID
            path = ["me","mailFolders",folderID,"messages"]
        }
        let top = session.request.caller == "agent" ? 5 : 50
        var query = [URLQueryItem(name:"$select",value:Self.summary),URLQueryItem(name:"$top",value:String(top))]
        if !filter.isEmpty { query.append(.init(name:"$filter",value:filter)) }
        let initial = try session.endpoint().url(segments:path,query:query)
        let kind = "page-" + (try TaskBasis.fingerprint(initial.absoluteString))
        var pages = ServicePagination(initial:initial)
        let response: ServiceResponse
        var responseCursor: String?
        if let cursor = input["cursor"]?.stringValue, !cursor.isEmpty {
            let next: String = try resolve(kind,cursor)
            responseCursor = next
            if let box { pages = try ServicePagination(initial:pageRoot(next,folder:box,delta:false)) }
            response = try await session.next(next,pages:&pages,headers:Self.prefer) { Self.validPage($0,query) }
        } else {
            response = try await session.send(.get,path:path,query:query,headers:Self.prefer)
        }
        let page = try OutlookOAuth.json(response)
        let items = try Self.rows(page,max:top).map { row -> CJ in
            let id = try Self.remote(row), folder = try Self.remote(row,"parentFolderId")
            let conversation = try Self.remote(row,"conversationId"), date = try row.field("receivedDateTime")
            let fraction = ISO8601DateFormatter()
            fraction.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
            guard box == nil || folder == box, threadID == nil || conversation == threadID,
                  let name = boxes.first(where:{ $0["id"] == .string(folder) })?["displayName"]?.stringValue,
                  let read = row["isRead"]?.boolValue, let flag = row["flag"]?["flagStatus"]?.stringValue,
                  date.count <= 64, date.hasSuffix("Z"),
                  fraction.date(from:date) != nil || ISO8601DateFormatter().date(from:date) != nil
            else { throw ComponentAdapterError.conflict }
            let sender = row["from"]?["emailAddress"]?["address"]?.stringValue
            let message = try CJ.object(["id":.string(issue("message",id)), "version":.string(version(row)),
                "thread":.string(issue("thread",conversation)), "subject":.string(Self.display(row["subject"]?.stringValue)),
                "account":.string(Self.display(account.name)), "folder":.string(Self.display(name)), "date":.string(date),
                "sender":.string(Self.display(sender)), "unread":.bool(!read), "starred":.bool(flag == "flagged")])
            try WorkspaceMailIndex.current?.record(row: message, object: id, revision: TaskBasis.fingerprint([
                folder, row.field("changeKey"), String(row["isDraft"] == .bool(true))
            ]))
            return message
        }
        var result: [String:CJ] = ["status":.string(items.isEmpty ? "empty" : "ok"),"items":.array(items)]
        if page["@odata.nextLink"] != nil {
            let next = try page.field("@odata.nextLink")
            if let box {
                let root = try pageRoot(next,folder:box,delta:false)
                guard next != responseCursor else { throw ComponentAdapterError.conflict }
                pages = ServicePagination(initial:root)
            }
            let url = try pages.next(next,on:session.endpoint())
            guard let parts = URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,
                  Self.validPage(parts,query) else { throw ComponentAdapterError.denied }
            if thread { result["status"] = .string("partial") }
            else { result["next"] = .string(try issue(kind,next)) }
        }
        return .object(result)
    }
}
