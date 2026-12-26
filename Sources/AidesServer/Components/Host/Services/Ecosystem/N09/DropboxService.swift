import AidesCore
import Foundation

extension EcoN09: ServiceAdapter {
    /// Dropbox files.content.read also permits an inline preview. Only a dedicated
    /// download may stage a persistent copy on this host or through Files.
    private static func purposes(for operation: String) -> Set<DataPurpose> {
        switch operation {
        case "download": [.display, .storage]
        case "refresh": [.display, .storage, .automation]
        default: [.display]
        }
    }

    static func requirePurposes(_ grant: DataPurposeGrant?, for operation: String, now: Date = .now) throws {
        guard let route = routes.first(where: { $0.operation == operation }) else {
            throw ComponentAdapterError.denied
        }
        try route.requirePurposes(grant, now: now)
    }

    private static func route(_ operation: String, _ keys: Set<String>, action: String = "read",
                              extra: Set<String> = []) -> ServiceRoute {
        .init(profile:"dropbox",operation:operation,action:action,origin:origin,endpoint:.official(origin),
              methods:["oauth"],scopes:metadata.union(extra),
              callers:action == "refresh" ? ["automation"] : operation == "recent" ? ["view","widget"] : ["view"],
              inputs:keys.union(["resource"]),uses:purposes(for: operation))
    }

    private static let selected: Set<String> = ["folder","id","version"]
    private static let source: Set<String> = ["folder","folderVersion","name","digest","handle"]
    static let routes = [
        route("browse",["folder","query","offset"]), route("recent",[]),
        route("details",selected), route("versions",selected),
        route("preview",selected.union(["page"]),extra:content),
        route("download",selected.union(["name","directory"]),action:"create",extra:content),
        route("mkdir",["folder","folderVersion","name"],action:"create",extra:write),
        route("rename",selected.union(["old","name"]),action:"update",extra:write),
        route("move",selected.union(["old","destination","destinationVersion"]),action:"update",extra:write),
        route("upload",source,action:"create",extra:write.union(content)),
        route("replace",source.union(selected),action:"update",extra:write.union(content)),
        route("refresh",[],action:"refresh")
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let drive = try DropboxDrive(session)
        do {
            try await drive.api.verify()
            switch drive.operation {
            case "browse","recent": return try await drive.browse()
            case "details","versions": return try await drive.details()
            case "refresh": return try await drive.refresh()
            case "mkdir","move","rename":
                let (result,path) = try await drive.api.change(drive.input,operation:drive.operation,folder:drive.folder)
                return drive.result([result.row(path)],version:result.version,status:"verified",path:path)
            case "download","preview": return try await drive.download()
            case "upload","replace": return try await drive.upload()
            default: throw ComponentAdapterError.denied
            }
        } catch DropboxIssue.missing, DropboxIssue.reset {
            throw ComponentAdapterError.conflict
        } catch let error as ServiceTransportError where error == .connection || error == .timeout {
            guard session.route.action == "read", drive.operation != "preview" else { throw error }
            if drive.operation == "recent", let cached = try await drive.offline() { return cached }
            return drive.result([],status:"unavailable")
        } catch let failure as DropboxFailure {
            guard session.route.action == "read", drive.operation != "preview" else {
                throw failure.status == "restricted" ? ComponentAdapterError.denied : .unavailable
            }
            return drive.result([],status:failure.status,retry:failure.retry)
        }
    }
}

private struct DropboxFailure: Error {
    let status: String
    var retry: Int?
}

struct DropboxDrive: Sendable {
    let session: ServiceSession
    let api: DropboxAPI
    var input: CJ { session.request.input }
    var folder: String { input["folder"]?.stringValue ?? "" }
    var resource: String { api.root.selector }
    var operation: String { session.route.operation }
    static let queryVersion = "dropbox-folder-v1"

    /// The scheduler constructs ConditionalRead for all network rules, including
    /// sync. Its ETag must never replace the Dropbox checkpoint cursor.
    static func acceptsInvocation(action: String, caller: String, conditional: Bool) -> Bool {
        if action == "refresh" { return caller == "automation" }
        return !conditional && (caller == "view" || caller == "widget" && action == "read")
    }

    init(_ session: ServiceSession) throws {
        let request = session.request, account = try session.principal()
        guard account.method == "oauth", account.entry == "dropbox", account.declaration == "dropbox",
              account.origin == EcoN09.origin, account.endpoint == nil, !account.privateNetwork, !account.expired,
              account.installation.uuidString == request.binding.component, request.binding.entry == account.entry,
              request.profile == "dropbox", request.operation["connection"] == .string("dropbox"),
              request.localModel == nil, request.mailBasis == nil,
              Self.acceptsInvocation(action:request.action,caller:request.caller,conditional:request.conditional != nil),
              let selector = request.selector, request.settings["resources"] == .array([.string(selector)]),
              request.input["resource"] == .string(selector) ||
                request.input["resource"] == nil && ["refresh","read"].contains(request.action),
              request.input["folder"] == nil || request.input["folder"]?.stringValue != nil,
              request.operation["id"] == .string(session.route.operation)
        else { throw ComponentAdapterError.denied }
        try EcoN09.requirePurposes(request.purposeGrant, for: session.route.operation)
        let root = try DropboxRoot(selector,subject:account.subject)
        _ = try root.chain(request.input["folder"]?.stringValue ?? "")
        let scope = try TaskBasis.fingerprint([account.id.uuidString,account.generation.uuidString,
            account.workspace.uuidString,account.installation.uuidString,selector,request.binding.id.uuidString,
            request.binding.generation?.uuidString ?? "",request.binding.area.uuidString,String(request.binding.version)])
        self.session = session
        api = DropboxAPI(root:root,scope:scope) { command,path,headers,limit in
            let response = try await session.send(command,path:path,headers:headers,limit:limit)
            switch response.status {
            case 400,401,403,429:
                switch command {
                case .post, .dropboxUpload: session.rejectSpecializedMutation()
                default: break
                }
                if response.status == 400 { throw ComponentAdapterError.invalid }
                if response.status == 429 { throw DropboxFailure(status:"rateLimited",retry:response.retryAfter ?? 60) }
                throw DropboxFailure(status:"restricted")
            case 503: throw DropboxFailure(status:"rateLimited",retry:response.retryAfter ?? 60)
            case 500...599: throw DropboxFailure(status:"unavailable")
            default: return response
            }
        }
    }

    func result(_ rows:[CJ], version:String = "", status:String? = nil, retry:Int? = nil,
                path:String? = nil, digest:String? = nil, next:Int? = nil, asOf:Date = .now) -> CJ {
        var value: [String:CJ] = [
            "source":.string("Dropbox"),"resource":.string(resource),"folder":.string(path ?? folder),
            "version":.string(version),"asOf":.string(asOf.ISO8601Format()),
            "status":.string(status ?? (rows.isEmpty ? "empty" : "ok"))
        ]
        if let retry { value["retryAfter"] = .int(retry) }
        if let digest { value["digest"] = .string(digest) }
        if session.request.caller != "automation" { value["summary"] = .array([.object(value)]) }
        if let next { value["next"] = .int(next) }
        value["items"] = .array(rows)
        return .object(value)
    }

    func browse() async throws -> CJ {
        guard let query = (input["query"] ?? .string("")).stringValue, query.utf8.count <= 1024,
              let offset = (input["offset"] ?? .int(0)).intValue, (0...10000).contains(offset)
        else { throw ComponentAdapterError.invalid }
        let parent = try await api.resolve(folder)
        let listing = try await api.listing(parent)
        guard try await api.resolve(folder) == parent else { throw ComponentAdapterError.conflict }
        if operation == "recent" {
            let files = listing.rows.filter { !$0.directory }.map { $0.row("") }
            return try result(DropboxAPI.recent(files),version:parent.version,status:listing.partial ? "partial" : nil)
        }
        let matches = listing.rows.filter {
            query.isEmpty || $0.name.range(of:query,options:[.caseInsensitive,.diacriticInsensitive]) != nil
        }.sorted { $0.lower < $1.lower }
        guard offset <= matches.count else { throw ComponentAdapterError.conflict }
        let rows = matches.dropFirst(offset).prefix(100).map { $0.row(folder) }
        let next = offset + rows.count
        return result(rows,version:parent.version,status:listing.partial ? "partial" : nil,
                      next:next < matches.count ? next : nil)
    }

    func details() async throws -> CJ {
        let parent = try await api.resolve(folder)
        let item = try await api.select(input,parent:parent)
        if operation == "versions" {
            let history = try await api.history(item,folder:folder)
            try await api.confirm(item,parent:parent,path:folder,name:item.name)
            return result(history.rows,version:item.version,status:history.partial ? "partial" : nil)
        }
        return result([item.row(folder)],version:item.version)
    }

    func refresh() async throws -> CJ {
        let parent = try await api.resolve("")
        return try await session.syncWithRows(queryVersion:Self.queryVersion,mode:.delta) { cursor, committed in
            if cursor.baseline != nil, committed["$root"] != .string(parent.version) { return .expired }
            let page = try await api.delta(cursor,parent:parent)
            guard case .page(var changes,let next,let baseline) = page else { return page }
            if next == nil { changes.append(.upsert("$root",.string(parent.version))) }
            return .page(changes,next:next,baseline:baseline)
        } project: { saved in
            guard saved["$root"] == .string(parent.version) else { throw ComponentAdapterError.conflict }
            let rows = saved.values.filter { $0.objectValue != nil }
            return try result(DropboxAPI.recent(rows),version:parent.version)
        }
    }

    /// Only transport loss may use the last independently permitted snapshot.
    /// Never use a cache to mask 401/403, a changed root, or a lost grant.
    func offline() async throws -> CJ? {
        for args: CJ in [.object(["resource":.string(resource)]),.object([:])] {
            if let saved = try await session.cachedSync(operation:"refresh",input:args,queryVersion:Self.queryVersion) {
                return result(saved.result["items"]?.list ?? [],version:saved.result["version"]?.text ?? "",
                              status:"unavailable",asOf:Date(timeIntervalSince1970:Double(saved.lastRefresh)))
            }
        }
        return nil
    }
}
