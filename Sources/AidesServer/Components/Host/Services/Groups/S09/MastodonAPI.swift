import AidesCore
import Foundation

struct MastodonRate: Error { let seconds: Int }

actor MastodonCooldown {
    static let shared = MastodonCooldown()
    private var blocked = [String: Date]()

    func check(_ account: String) throws {
        if let until = blocked[account], until > Date.now {
            throw MastodonRate(seconds: max(1, Int(until.timeIntervalSinceNow.rounded(.up))))
        }
    }

    func delay(_ account: String, seconds: Int) {
        blocked = blocked.filter { $0.value > Date.now }
        blocked[account] = max(blocked[account] ?? .distantPast, Date.now.addingTimeInterval(Double(seconds)))
    }
}

struct MastodonAPI: Sendable {
    typealias Send = @Sendable (ServiceCommand, [String], [URLQueryItem], [String: String]) async throws -> ServiceResponse
    let access: MastodonAccess
    let send: Send
    static let statuses = ["api", "v1", "statuses"]

    static func decode(_ response: ServiceResponse) throws -> CJ {
        switch response.status {
        case 401, 403: throw ComponentAdapterError.denied
        case 404, 409, 410, 422: throw ComponentAdapterError.conflict
        case 429, 503: throw MastodonRate(seconds: max(1, min(86400, response.retryAfter ?? 5)))
        case 200: break
        default: throw ComponentAdapterError.unavailable
        }
        guard response.body.count <= 2 << 20,
              let value = try? JSONDecoder().decode(CJ.self, from: response.body) else {
            throw ComponentAdapterError.invalid
        }
        return value
    }

    func verifyActor() async throws -> String {
        let row = try Self.decode(await send(.get, ["api", "v1", "accounts", "verify_credentials"], [], [:]))
        guard row["id"] == .string(access.owner), let name = row["username"]?.stringValue,
              name.wholeMatch(of: /[A-Za-z0-9_]{1,64}/) != nil,
              row["acct"] == .string(name), row["suspended"] != .bool(true),
              row["moved"] == nil || row["moved"] == .null else { throw ComponentAdapterError.denied }
        return name
    }

    func list() async throws -> CJ {
        let input = access.input
        let requested = input["page"]?.text ?? ""
        guard let page = Int(requested.isEmpty ? "1" : requested), (1...10).contains(page),
              requested.isEmpty || requested == String(page) else { throw ComponentAdapterError.invalid }
        let author = try MastodonAccess.checked(input["author"]?.text ?? "", bytes: 320)
        let query = try MastodonAccess.checked(input["query"]?.text ?? "", bytes: 512)
        let home = access.operation == "home"
        let path = ["api", "v1"] + (home ? ["timelines", "home"] : ["bookmarks"])
        var params = [URLQueryItem(name: "limit", value: "20")]
        var url = try access.site.endpoint.url(segments: path, query: params)
        var pages = ServicePagination(initial: url, maxPages: 11)
        var seen = Set<String>()
        var bytes = 0
        for index in 1...page {
            let response = try await send(.get, path, params, [:])
            if home, response.status == 206 { return access.output([], status: "partial") }
            bytes += response.body.count
            guard bytes <= 12 << 20, let rows = try Self.decode(response).arrayValue, rows.count <= 20
            else { throw ComponentAdapterError.invalid }
            let next = try access.site.nextLink(response.headers["link"], from: url, pages: &pages) { items in
                items.contains(where: { $0.name == "max_id" }) && items.allSatisfy {
                    ($0.name == "max_id" && MastodonAccess.numeric($0.value ?? "")) ||
                    ($0.name == "limit" && $0.value == "20")
                }
            }
            if let next {
                guard let items = URLComponents(url: next, resolvingAgainstBaseURL: false)?.queryItems,
                      let cursor = items.first(where: { $0.name == "max_id" })?.value,
                      seen.insert(cursor).inserted else { throw ServiceTransportError.pagination }
                params = items
                url = next
            }
            if index == page {
                var ids = Set<String>()
                var items = [CJ]()
                for row in rows {
                    guard let status = try MastodonStatus(row, access: access),
                          ids.insert(status.id).inserted,
                          author.isEmpty || status.author.localizedCaseInsensitiveContains(author),
                          query.isEmpty || status.visibleBody.localizedCaseInsensitiveContains(query)
                    else { continue }
                    items.append(status.item())
                }
                return access.output(items, status: page == 10 && next != nil ? "partial" : nil,
                                     next: next != nil && page < 10 ? page + 1 : nil)
            }
            if next == nil { return access.output([]) }
        }
        throw ComponentAdapterError.invalid
    }

    func status(_ id: String) async throws -> MastodonStatus? {
        guard MastodonAccess.numeric(id), access.canRead else { throw ComponentAdapterError.denied }
        let response = try await send(.get, Self.statuses + [id], [], [:])
        if [404, 410].contains(response.status) { return nil }
        let row = try Self.decode(response)
        guard row["id"] == .string(id), row["reblog"] == nil || row["reblog"] == .null else {
            throw ComponentAdapterError.conflict
        }
        return try MastodonStatus(row, access: access)
    }

    func selected(beforeWrite: @Sendable () async throws -> Void) async throws -> CJ {
        let id = try access.input.field("id")
        let detail = access.operation == "detail"
        guard let current = try await status(id) else {
            if detail { return access.output([], status: "removed") }
            throw ComponentAdapterError.conflict
        }
        if detail { return access.output([current.item(reveal: true)]) }
        guard ["bookmark", "unbookmark"].contains(access.operation) else { throw ComponentAdapterError.denied }
        let desired = access.operation == "bookmark"
        guard current.author == access.input["author"]?.stringValue, current.version == access.input["version"]?.text,
              current.bookmarked != desired else { throw ComponentAdapterError.conflict }
        try await beforeWrite()
        let path = Self.statuses + [id, desired ? "bookmark" : "unbookmark"]
        let row = try Self.decode(await send(.post(.object([:])), path, [], [:]))
        guard row["id"] == .string(id), row["bookmarked"] == .bool(desired),
              let after = try await status(id), after.bookmarked == desired,
              after.contentVersion == current.contentVersion else { throw ComponentAdapterError.unknown }
        return access.output([after.item()])
    }
}
