import AidesCore
import Foundation

/// The user selects one page or one data source, never a workspace search.
/// Notion grants inherited access to descendants. Aides deliberately doesn't.
enum NotionService: ServiceAdapter {
    static let origin = "https://api.notion.com"
    static let version = "2025-09-03"
    static let permissions: Set<String> = ["content.read", "content.insert", "content.update"]

    static func validateAccount(_ account: HostAccount) throws {
        guard account.declaration == "notion", account.origin == origin, account.method == "token", account.endpoint == nil,
              !account.privateNetwork, NotionAPI.valid(account.subject),
              account.scopes.contains("content.read"), account.scopes.isSubset(of: permissions)
        else { throw ComponentAdapterError.denied }
    }

    // Personal access tokens also return a bot from /users/me. Such a bot
    // inherits its user's access instead of requiring explicit page sharing.
    static func internalBot(_ me: CJ, workspace: String) -> Bool {
        guard me["object"] == .string("user"), me["type"] == .string("bot"),
              let bot = me["bot"], bot["workspace_id"] == .string(workspace),
              let owner = bot["owner"] else { return false }
        return owner["type"] == .string("workspace") && owner["workspace"] == .bool(true) && owner["user"] == nil
    }

    static func route(_ id: String, _ inputs: Set<String> = [], action: String = "read",
                      scope: String? = nil) -> ServiceRoute {
        var scopes: Set<String> = ["content.read"]
        if let scope { scopes.insert(scope) }
        return ServiceRoute(profile: "notion", operation: id, action: action, origin: origin,
                            endpoint: .official(origin + "/v1"), methods: ["token"], scopes: scopes,
                            callers: id == "query" ? ["view","agent","widget"] : ["view","agent"],
                            inputs: inputs.union(["resource"]))
    }

    static let routes = [
        route("page"), route("schema"), route("blocks", ["search"]),
        route("query", ["property", "name", "type", "value", "cursor"]),
        route("createpage", ["version","title"], action:"create", scope:"content.insert"),
        route("createrecord", ["version","title"], action:"create", scope:"content.insert"),
        route("append", ["version","type","text"], action:"update", scope:"content.insert"),
        route("editblock", ["id","version","type","old","text"], action:"update", scope:"content.update"),
        route("editproperty", ["id","version","property","name","type","old","value"],
              action:"update", scope:"content.update")
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let api = try NotionAPI(session)
        do {
            try await api.verify()
            if session.route.action == "read" { return try await api.read() }
            return try await NotionWrites.shared.perform(api)
        } catch let error as ServiceTransportError where session.route.action == "read" && [.timeout, .connection].contains(error) {
            return api.result([], status: "unavailable")
        } catch let issue as NotionIssue {
            guard session.route.action == "read" else {
                throw issue.status == "restricted" ? ComponentAdapterError.denied : .unavailable
            }
            return api.result([], status: issue.status, retry: issue.retry)
        }
    }
}

struct NotionIssue: Error {
    let status: String
    var retry: Int?
}

/// Honor provider backoff across all Areas, readers and approvals sharing
/// one credential generation. Never retry here, including after a write.
private actor NotionBackoff {
    static let shared = NotionBackoff()
    private var until: [UUID:ContinuousClock.Instant] = [:]

    func check(_ id: UUID) throws {
        guard let deadline = until[id] else { return }
        let now = ContinuousClock.now
        if deadline <= now { until.removeValue(forKey:id); return }
        let remaining = (deadline - now).components
        throw NotionIssue(status:"rateLimited", retry:Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
    }

    func wait(_ id: UUID, seconds: Int?) {
        let now = ContinuousClock.now
        until = until.filter { $0.value > now }
        let deadline = now + .seconds(min(max(seconds ?? 1, 1), 86400))
        until[id] = max(until[id] ?? now, deadline)
    }
}

struct NotionAPI: Sendable {
    let session: ServiceSession
    let resource: String
    let workspace: String
    let database: String?
    let root: String
    var input: CJ { session.request.input }
    var operation: String { session.route.operation }

    static func valid(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString.lowercased() == id }

    init(_ session: ServiceSession) throws {
        let principal = try session.principal(), input = session.request.input
        try NotionService.validateAccount(principal)
        guard principal.declaration == "notion",
              let selector = session.request.selector,
              input["resource"] == .string(selector) || (session.route.action == "read" && input["resource"] == nil),
              input.objectValue?.values.allSatisfy({ $0.stringValue != nil }) == true
        else { throw ComponentAdapterError.denied }
        let parts = selector.components(separatedBy: "/")
        guard parts.first == principal.subject, let id = parts.last, Self.valid(id)
        else { throw ComponentAdapterError.denied }
        switch session.route.operation {
        case "page", "blocks", "createpage", "append", "editblock":
            guard parts.count == 3, parts[1] == "page" else { throw ComponentAdapterError.denied }
            database = nil
        case "schema", "query", "createrecord", "editproperty":
            guard parts.count == 4, parts[1] == "source", Self.valid(parts[2]) else { throw ComponentAdapterError.denied }
            database = parts[2]
        default: throw ComponentAdapterError.denied
        }
        self.session = session
        resource = selector
        workspace = principal.subject
        root = id
    }

    func send(_ path: [String], command: ServiceCommand = .get, query: [URLQueryItem] = []) async throws -> CJ {
        let generation = try session.principal().generation
        try await NotionBackoff.shared.check(generation)
        let response = try await session.send(command, path: path, query: query,
                                             headers: ["Notion-Version": NotionService.version])
        if [400,401,403,404,429].contains(response.status) {
            // Reset only for an explicit refusal of the mutation itself.
            // Failure of a subsequent GET still yields an unknown outcome.
            switch command {
            case .post, .patch: session.rejectSpecializedMutation()
            default: break
            }
        }
        switch response.status {
        case 200, 201: return try ComponentJSONDocument.decode(response.body, path: "notion")
        case 401, 403, 404: throw NotionIssue(status: "restricted")
        case 400: throw ComponentAdapterError.invalid
        case 429:
            await NotionBackoff.shared.wait(generation, seconds: response.retryAfter)
            throw NotionIssue(status: "rateLimited", retry: response.retryAfter ?? 1)
        case 409, 412: throw ComponentAdapterError.conflict
        default: throw NotionIssue(status: "unavailable")
        }
    }

    func verify() async throws {
        let me = try await send(["users","me"])
        guard NotionService.internalBot(me, workspace: workspace) else { throw ComponentAdapterError.denied }
    }

    func result(_ rows: [CJ], status: String? = nil, path: String? = nil, version: String = "",
                next: String? = nil, retry: Int? = nil) -> CJ {
        var out: [String:CJ] = [
            "source": .string(ServiceRowText.qualified("Notion", by: operation)), "asOf": .string(Date.now.ISO8601Format()),
            "status": .string(status ?? (rows.isEmpty ? "empty" : "ok")),
            "resource": .string(resource), "path": .string(path ?? resource), "version": .string(version)
        ]
        if let next { out["next"] = .string(next) }
        if let retry { out["retryAfter"] = .int(retry) }
        if session.request.caller != "agent" { out["summary"] = .array([.object(out)]) }
        out["items"] = .array(rows)
        return .object(out)
    }

    func row(_ id: String, title: String, type: String, version: String, value: String = "",
             editable: Bool = false, depth: Int? = nil) -> CJ {
        var fields: [String:CJ] = [
            "id": .string(id), "title": .string(title), "type": .string(type), "version": .string(version),
            "detail": .string(ServiceRowText.details([type, version, id])), "value": .string(value),
            "editable": .bool(editable)
        ]
        if let depth { fields["depth"] = .int(depth) }
        return .object(fields)
    }

    @discardableResult
    func validate(_ item: CJ, _ type: String, expected: String? = nil) throws -> String {
        guard item["object"] == .string(type), let id = item["id"]?.stringValue, Self.valid(id),
              expected == nil || expected == id, item["in_trash"] != .bool(true), item["archived"] != .bool(true)
        else { throw ComponentAdapterError.denied }
        return id
    }

    /// Omit all mentions, links and other metadata, including child-page previews.
    func plain(_ rich: CJ?) -> String {
        let text = rich?.list.map {
            $0["type"] == .string("text") ? ($0["text"]?["content"]?.stringValue ?? "") : "…"
        }.joined() ?? ""
        return String(decoding: text.utf16.prefix(2000), as: UTF16.self)
    }

    func title(_ page: CJ) -> String {
        let property = page["properties"]?.objectValue?.values.first { $0["type"] == .string("title") }
        return plain(property?["title"])
    }

    func page() async throws -> CJ {
        let page = try await send(["pages",root])
        try validate(page, "page", expected: root)
        return page
    }

    func source() async throws -> CJ {
        guard let database else { throw ComponentAdapterError.denied }
        let data = try await send(["data_sources",root])
        try validate(data, "data_source", expected: root)
        guard data["parent"]?["type"] == .string("database_id"),
              data["parent"]?["database_id"] == .string(database) else { throw ComponentAdapterError.denied }
        return data
    }

    func schema(_ data: CJ) throws -> [CJ] {
        let version = try data.field("last_edited_time")
        guard let properties = data["properties"]?.objectValue, properties.count <= 256
        else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        return try properties.keys.sorted().compactMap { name in
            guard let property = properties[name], let type = property["type"]?.stringValue,
                  ["title","rich_text","checkbox"].contains(type) else { return nil }
            let id = try property.field("id")
            guard seen.insert(id).inserted, id.utf8.count <= 256, name.utf8.count <= 512,
                  property["name"] == .string(name) else { throw ComponentAdapterError.invalid }
            return row(id, title: name, type: type, version: version)
        }
    }

    func read() async throws -> CJ {
        if operation == "blocks" { return try await blocks() }
        if operation == "query" { return try await query() }
        if operation == "page" {
            let page = try await page(), version = try page.field("last_edited_time")
            let title = title(page)
            return result([row(root, title: title, type: "page", version: version, value: title)],
                          path: resource + " / " + title, version: version)
        }
        let data = try await source()
        return result(try schema(data), path: resource + " / " + plain(data["title"]),
                      version: try data.field("last_edited_time"))
    }
}
