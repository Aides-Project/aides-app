import AidesCore
import Foundation

enum WebDAVService: ServiceAdapter {
    static let origin = "https://webdav.invalid"
    static let routes: [ServiceRoute] = [
        route("capabilities", [], callers: ["view"]),
        route("browse", ["path","offset"]),
        route("inspect", ["path"]),
        route("previewfile", ["path","etag","page"], scopes: ["dav.read"], callers: ["view"]),
        route("download", ["path","etag"], scopes: ["dav.read"], callers: ["view"]),
        route("upload", ["path","handle"], action: "create", scopes: ["dav.create","dav.read"], callers: ["view"]),
        route("replace", ["path","handle","etag"], action: "update", scopes: ["dav.replace","dav.read"], callers: ["view"]),
        route("mkdir", ["path"], action:"create", scopes:["dav.create"]),
        route("move", ["path","etag","destination"], action:"update", scopes:["dav.move"]),
        route("copy", ["path","etag","destination"], action:"create", scopes:["dav.create"]),
        route("refresh", [], action:"refresh", scopes:["dav.sync"], callers:["automation"]),
        route("snapshot", [], scopes:["dav.sync"], callers:["widget","view"])
    ]

    static func route(_ operation: String, _ fields: Set<String>, action: String = "read",
                      scopes: Set<String> = [], callers: Set<String> = ["view","agent"]) -> ServiceRoute {
        .init(profile: "webdav", operation: operation, action: action, origin: origin,
              endpoint: .bound, methods: ["appPassword"], scopes: scopes.union(["dav.list"]),
              callers: callers, inputs: fields.union(["resource"]))
    }

    static func endpoint(_ account: HostAccount) throws -> ServiceEndpoint {
        guard account.declaration == "webdav", account.origin == origin, account.method == "appPassword",
              !account.subject.contains(":"), ManualConnectionPolicy.permitsWebDAV(account.scopes),
              let address = account.endpoint else { throw ComponentAdapterError.denied }
        let target = try ServiceEndpoint(bound: address, privateNetwork: account.privateNetwork)
        let root = try target.url().path(percentEncoded:false)
        guard target.scheme == "https", target.host != "webdav.invalid",
              !root.unicodeScalars.contains(where: { $0.properties.isBidiControl || $0.properties.isDefaultIgnorableCodePoint })
        else { throw ComponentAdapterError.denied }
        return target
    }

    static func review(_ request: HostRequest) async throws -> String? {
        guard let route = routes.first(where:{ request.operation["id"] == .string($0.operation) }) else {
            throw ComponentAdapterError.denied
        }
        let client = try await WebDAVClient(route.authorize(request,transport:.init()))
        if ["upload","replace"].contains(route.operation) { return try await client.uploadReview() }
        if ["mkdir","move","copy"].contains(route.operation) { return try client.changesReview() }
        return nil
    }

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let client = try WebDAVClient(session)
        let output: CJ
        do {
            switch session.route.operation {
            case "capabilities": output = try await client.capabilities()
            case "browse", "inspect": output = try await client.list()
            case "previewfile": return try await client.preview()
            case "download": output = try await client.download()
            case "upload","replace": output = try await client.upload()
            case "move","copy","mkdir": output = try await client.change()
            case "versions": output = try await client.versions()
            case "refresh","snapshot":
                if let files = client.nextcloud { output = try await client.nextcloudSnapshot(files) }
                else { output = try await client.snapshot() }
            default: throw ComponentAdapterError.denied
            }
        } catch let failure as WebDAVFailure where !session.possibleMutation && session.route.action == "read" {
            if session.route.operation == "previewfile" {
                throw failure.status == "restricted" ? ComponentAdapterError.denied : ComponentAdapterError.unavailable
            }
            // A missing item is useful reconciliation evidence. A missing
            // collection must not masquerade as an empty successful listing.
            var fields = client.result(failure.code == 404 && session.route.operation == "inspect"
                ? "empty" : failure.status)
            fields["retryAfter"] = failure.retryAfter.map(CJ.int)
            output = .object(fields)
        } catch let failure as ServiceTransportError where session.route.action == "read" &&
                     (failure == .timeout || failure == .connection) {
            if session.route.operation == "previewfile" { throw ComponentAdapterError.unavailable }
            // The original package declared a closed status enumeration.
            // Negotiate the finer state only when both projections allow it.
            let fields = session.request.operation["output"]?["properties"]
            let canReportOffline = session.route.operation == "browse" &&
                fields?["status"]?["enum"]?.strings.contains("offline") == true &&
                fields?["summary"]?["items"]?["properties"]?["status"]?["enum"]?.strings.contains("offline") == true
            output = .object(client.result(canReportOffline && failure == .connection ? "offline" : "unavailable"))
        }
        guard session.request.caller == "view", var fields = output.objectValue else { return output }
        // Render a status row even when the directory or the result is empty.
        // No descriptor, opaque file handle or nested row is copied here.
        let keys: Set<String> = ["status","source","path","asOf","methods","retryAfter","digest","stale","next"]
        fields["summary"] = .array([.object(fields.filter { keys.contains($0.key) })])
        return .object(fields)
    }
}

struct WebDAVFailure: Error {
    let code: Int
    let status: String
    var retryAfter: Int?

    init(_ response: ServiceResponse) throws {
        code = response.status
        switch response.status {
        case 401, 403: status = "restricted"
        case 404: status = "unavailable"
        case 405, 501: status = "unsupported"
        case 429, 503:
            status = "rateLimited"
            retryAfter = response.retryAfter
        case 409, 412: throw ComponentAdapterError.conflict
        default: throw ComponentAdapterError.failed
        }
    }
}

struct WebDAVClient: Sendable {
    let session: ServiceSession
    let source: String
    let path: WebDAVPath
    let nextcloud: NextcloudFiles?
    func remote(_ item: WebDAVPath) -> [String] { (nextcloud?.root.parts ?? []) + item.parts }
    var input: CJ { session.request.input }
    var agent: Bool { session.request.caller == "agent" }

    init(_ session: ServiceSession) throws {
        let request = session.request
        let account = try session.principal()
        if session.route.profile == "nextcloud" {
            nextcloud = try NextcloudFiles(session)
        } else {
            guard session.route.profile == "webdav", request.selector == "dav",
                  request.settings["resources"] == .array([.string("dav")]) else {
                throw ComponentAdapterError.denied
            }
            _ = try WebDAVService.endpoint(account)
            nextcloud = nil
        }
        if request.caller == "agent" {
            guard let basis = request.mailBasis, basis.agentVersion == 1,
                  basis.selectedConnectors?.contains(request.binding.id) == true,
                  let local = request.localModel, local == basis.target.provider.isLocal,
                  account.scopes.isSuperset(of: ["dav.agent", local ? "dav.local" : "dav.cloud"]),
                  local || (basis.approvedCloud && basis.target.connection != nil && basis.method != nil &&
                      (basis.reviewer == nil || account.scopes.contains("dav.local"))) else {
                throw ComponentAdapterError.denied
            }
        }
        self.session = session
        source = request.caller == "agent" ? (nextcloud == nil ? "WebDAV" : "Nextcloud") : account.name
        let optional = ["browse","capabilities","snapshot","refresh"].contains(session.route.operation)
        guard let text = (request.input["path"] ?? .string("")).stringValue else { throw ComponentAdapterError.invalid }
        path = try WebDAVPath(text, root: optional)
    }

    func result(_ status: String, rows: [CJ] = [], path selected: WebDAVPath? = nil) -> [String:CJ] {
        ["status":.string(status), "items":.array(rows), "path":.string((selected ?? path).text),
         "source":.string(source), "asOf":.string(ISO8601DateFormatter().string(from:.now))]
    }

    func capabilities() async throws -> CJ {
        let response = try await session.send(.options, path: remote(path), limit: 65536, trailingSlash: nextcloud != nil)
        guard [200,204].contains(response.status) else { throw try WebDAVFailure(response) }
        let allowed = Set((response.headers["allow"] ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        })
        let methods = ["PROPFIND","GET","PUT","MKCOL","MOVE","COPY"].filter(allowed.contains)
        var fields = result(methods.isEmpty ? "unsupported" : "ok")
        fields["methods"] = .string(methods.joined(separator: ", "))
        return .object(fields)
    }

    func find(_ target: WebDAVPath, depth: Int) async throws -> (selfItem: WebDAVEntry, children: [WebDAVEntry]) {
        try await checkParents(of:target)
        return try await lookup(target,depth:depth)
    }

    /// A manually entered path may skip the browser. Require an exact
    /// collection at each prefix, starting at this account's bound root.
    /// Depth zero never enumerates unrelated files along the way.
    func checkParents(of target: WebDAVPath) async throws {
        for length in target.parts.indices {
            let parent = try WebDAVPath(target.parts.prefix(length).joined(separator:"/"),root:true)
            let entry = try await lookup(parent,depth:0).selfItem
            guard entry.kind == "folder", !entry.partial else { throw ComponentAdapterError.denied }
        }
    }

    private func lookup(_ target: WebDAVPath, depth: Int) async throws -> (selfItem: WebDAVEntry, children: [WebDAVEntry]) {
        if let nextcloud { return try await nextcloud.checked(target, depth: depth) }
        let response = try await session.send(.propfind(depth:depth), path:target.parts)
        guard response.status == 207 else { throw try WebDAVFailure(response) }
        let endpoint = try session.endpoint()
        let rows = try target.checked(response.multistatus(on:endpoint), on:endpoint, depth:depth)
        guard rows.selfItem.usable else { throw ComponentAdapterError.denied }
        return rows
    }

    func list() async throws -> CJ {
        let browse = session.route.operation == "browse"
        guard let start = (input["offset"] ?? .int(0)).intValue, (0...4096).contains(start) else {
            throw ComponentAdapterError.invalid
        }
        let items = try await find(path, depth:browse ? 1 : 0)
        guard !browse || items.selfItem.kind == "folder" else { throw ComponentAdapterError.invalid }
        let all = browse ? items.children.sorted { $0.path.name < $1.path.name } : [items.selfItem]
        let page = all.dropFirst(start).prefix(agent ? 10 : 50)
        let more = start + page.count < all.count
        let partial = items.selfItem.partial || page.contains(where: \.partial) || agent && more
        if agent {
            for row in page {
                _ = try ContentUse.screen(row.path.text)
                _ = try ContentUse.screen(row.etag)
            }
        }
        var fields = result(partial ? "partial" : page.isEmpty ? "empty" : "ok", rows: page.map(\.row))
        if agent, nextcloud != nil {
            fields["path"] = .string("")
            fields["items"] = .array(page.map {
                var item = $0.row.objectValue ?? [:]
                for key in ["etag", "path", "detail"] { item[key] = .string("") }
                return .object(item)
            })
        }
        if more { fields["next"] = .int(start + page.count) }
        return .object(fields)
    }
}
