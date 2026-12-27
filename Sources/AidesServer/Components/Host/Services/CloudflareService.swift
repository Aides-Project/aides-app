import AidesCore
import Foundation

enum CloudflareService: ServiceAdapter {
    static let origin = "https://api.cloudflare.com"
    static let base = origin + "/client/v4"
    static let permissions: Set<String> = [
        "account.read", "zone.read", "settings.read", "ssl.read", "dns.read",
        "dns.write", "cache.purge", "workers.read", "pages.read", "r2.read", "analytics.read"
    ]

    static func validID(_ value: String) -> Bool { value.wholeMatch(of: /[0-9a-f]{32}/) != nil }

    static func route(_ name: String, _ scopes: Set<String>, inputs: Set<String> = [],
                      action: String = "read", widget: Bool = false) -> ServiceRoute {
        // An OAuth grant cannot authorize a token-only route, even if a
        // future permission mapping accidentally includes its scope.
        let reviewedRead = action == "read" && ["zones","zone","dns"].contains(name)
        return .init(profile: "cloudflare", operation: name, action: action, origin: origin, endpoint: .official(base),
              methods: reviewedRead ? ["token","oauth"] : ["token"], scopes: scopes,
              callers: action == "refresh" ? ["automation"] : widget ? ["agent","view","widget"] : ["agent","view"],
              inputs: inputs.union(["resource"]))
    }

    static let routes: [ServiceRoute] = [
        route("zones", ["zone.read"], inputs: ["cursor"]),
        route("zone", ["zone.read"], widget: true),
    ] + CloudflareAPI.inventoryRoutes + CloudflareAPI.analyticsRoutes + CloudflareAPI.dnsRoutes

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let api = try CloudflareAPI(session)
        do {
            return try await api.run()
        } catch let issue as CloudflareIssue {
            guard api.reading else { throw issue.failure }
            var fields: [String:CJ] = [:]
            if let seconds = issue.retry { fields["retryAfter"] = .int(seconds) }
            return api.result([], status: issue.status, fields: fields)
        }
    }
}

struct CloudflareIssue: Error {
    let status: String
    let retry: Int?
    init(_ status: String, retry: Int? = nil) { self.status = status; self.retry = retry }
    var failure: ComponentAdapterError { status == "restricted" ? .denied : .unavailable }
}

struct CloudflareAPI {
    let session: ServiceSession
    let account: String
    let resource: String
    let parts: [String]
    let operation: String
    let input: CJ
    let now = Date()
    var reading: Bool { session.route.action == "read" }
    var zoneID: String { parts.count == 2 ? parts[1] : "" }
    var zones: [String] { ["zones", zoneID] }
    var accounts: [String] { ["accounts", account] }

    init(_ session: ServiceSession) throws {
        let principal = try session.principal()
        guard principal.declaration == "cloudflare", CloudflareService.validID(principal.subject),
              let selector = session.request.selector,
              session.request.input["resource"].map({ $0 == .string(selector) }) ?? true,
              ["read","refresh"].contains(session.route.action) || session.request.input["resource"] != nil
        else { throw ComponentAdapterError.denied }
        self.session = session
        account = principal.subject
        input = session.request.input
        operation = session.route.operation
        resource = selector
        parts = selector.components(separatedBy: "/")
        guard parts.first == account else { throw ComponentAdapterError.denied }
    }

    func result(_ rows: [CJ], status: String? = nil, fields: [String:CJ] = [:]) -> CJ {
        var out = fields
        out["source"] = fields["source"] ?? .string(ServiceRowText.qualified("Cloudflare", by: operation))
        out["resource"] = .string(resource)
        out["asOf"] = .string(now.ISO8601Format())
        out["items"] = .array(rows)
        out["status"] = .string(status ?? (rows.isEmpty ? "empty" : "ok"))
        if session.request.caller == "view" { out["summary"] = .array([.object(out.filter { $0.key != "items" })]) }
        return .object(out)
    }

    func row(_ title: String, _ detail: String, _ fields: [String:CJ] = [:]) -> CJ {
        var item = fields
        item["title"] = .string(title)
        item["detail"] = .string(detail)
        return .object(item)
    }

    func checked(_ response: ServiceResponse) throws -> CJ {
        switch response.status {
        case 401, 403: throw CloudflareIssue("restricted")
        case 429: throw CloudflareIssue("rateLimited", retry: response.retryAfter)
        case 409, 412: throw ComponentAdapterError.conflict
        case 200, 201: break
        default: throw CloudflareIssue("unavailable")
        }
        return try ComponentJSONDocument.decode(response.body, path: "cloudflare")
    }

    func rest(_ path: [String], _ query: [URLQueryItem] = [], command: ServiceCommand = .get) async throws -> CJ {
        let body = try checked(await session.send(command, path: path, query: query))
        guard body["success"] == .bool(true), body["errors"] == nil || body["errors"] == .array([]),
              body["result"] != nil else { throw CloudflareIssue("unavailable") }
        return body
    }

    func page(_ path: [String], query: [URLQueryItem] = [], key: String? = nil,
              project: (CJ) throws -> CJ) async throws -> CJ {
        let cursor = input["cursor"] ?? .string("1")
        guard let number = Int(cursor.text), (1...10000).contains(number), String(number) == cursor.text
        else { throw ComponentAdapterError.invalid }
        let body = try await rest(path, query + [.init(name:"page", value:cursor.text), .init(name:"per_page", value:"20")])
        let info = body["result_info"]
        let list = key.map { body["result"]?[$0] } ?? body["result"]
        guard let entries = list?.arrayValue, entries.count <= 20,
              info?["page"] == nil || info?["page"] == .int(number),
              info?["count"] == nil || info?["count"] == .int(entries.count)
        else { throw ComponentAdapterError.invalid }
        let more = info?["total_pages"]?.intValue.map { $0 > number } ??
            info?["total_count"]?.intValue.map { $0 > number * 20 } ?? (entries.count == 20)
        guard !more || !entries.isEmpty else { throw ComponentAdapterError.invalid }
        return result(try entries.map(project), fields: more ? ["next":.string(String(number + 1))] : [:])
    }

    func zone(_ record: CJ, expected: String? = nil) throws -> CJ {
        let id = try record.field("id"), name = try record.field("name"), status = try record.field("status")
        guard CloudflareService.validID(id), expected == nil || expected == id,
              record["account"]?["id"] == .string(account), Self.hostname(name) else { throw ComponentAdapterError.denied }
        let servers = record["name_servers"]?.strings.filter(Self.hostname).joined(separator: ", ") ?? ""
        return row(name, status, ["id":.string(id), "name":.string(name), "status":.string(status),
                                  "nameservers":.string(servers)])
    }

    static func hostname(_ value: String) -> Bool {
        value.utf8.count <= 253 && value.components(separatedBy: ".").allSatisfy {
            $0.wholeMatch(of: /[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?/) != nil
        }
    }

    func run() async throws -> CJ {
        if operation == "zones" {
            guard resource == account else { throw ComponentAdapterError.denied }
            return try await page(["zones"], query: [.init(name: "account.id", value: account)]) { try zone($0) }
        }
        if ["workers","versions","deployments","pages","pagedeployments","buckets"].contains(operation) {
            return try await inventory()
        }
        if ["workerstats","usage"].contains(operation) || (operation == "refresh" && parts.count == 3) {
            return try await analytics()
        }
        if operation == "refresh", try !session.principal().scopes.contains("zone.read") {
            throw ComponentAdapterError.denied
        }
        guard CloudflareService.validID(zoneID) else { throw ComponentAdapterError.denied }
        let response = try await rest(zones)
        let current = try zone(response["result"] ?? .null, expected: zoneID)
        let name = try current.field("name")
        switch operation {
        case "dns","dnscreate","dnsupdate","dnsdelete": return try await dns(name)
        case "purge": return try await purge(name)
        case "traffic": return try await analytics(verifiedZone: name)
        case "security","refresh": return try await analytics()
        case "settings": return try await settings()
        case "certificates": return try await certificates()
        case "zone": return result([current], fields: ["zone":.string(name)])
        default: throw ComponentAdapterError.denied
        }
    }
}
