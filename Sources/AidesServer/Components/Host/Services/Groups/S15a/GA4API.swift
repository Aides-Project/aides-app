import AidesCore
import Foundation

struct GA4API: Sendable {
    enum Read: Sendable {
        case accounts([URLQueryItem])
        case streams(String, [URLQueryItem])
        case report(String, CJ)
    }
    struct Throttled: Error { let seconds: Int }
    let scope: GA4Scope
    let now: Date
    let send: @Sendable (Read) async throws -> ServiceResponse

    func execute() async throws -> CJ {
        var response: [String:CJ]
        do {
            let properties = try await directory()
            if let resource = scope.resource {
                guard let property = properties.first(where: { $0["resource"] == .string(resource) })?["property"]?.stringValue
                else { throw ComponentAdapterError.denied }
                response = try await report(property)
                if scope.caller == "view", let host = try await website(property) {
                    response["host"] = .string(host)
                }
            } else {
                let start = (scope.page - 1) * GA4Scope.pageSize
                guard start == 0 || start < properties.count else { throw ComponentAdapterError.conflict }
                let rows = Array(properties.dropFirst(start).prefix(GA4Scope.pageSize))
                response = ["status": .string(rows.isEmpty ? "empty" : "ok"), "page": .int(scope.page),
                            "items": .array(rows)]
                if start + rows.count < properties.count { response["next"] = .int(scope.page + 1) }
            }
        } catch let throttle as Throttled {
            response = ["status": .string("rateLimited"), "retryAfter": .int(throttle.seconds)]
        } catch let failure as ServiceTransportError where [.timeout, .connection].contains(failure) {
            response = ["status": .string("offline")]
        } catch ComponentAdapterError.unavailable {
            response = ["status": .string("unavailable")]
        }
        response["source"] = .string("ga4")
        response["fetched"] = .string(now.ISO8601Format())
        if response["items"] == nil { response["items"] = .array([]) }
        let result = CJ.object(response)
        guard try JSONEncoder().encode(result).count <= 32_000 else { throw ComponentAdapterError.limit }
        return result
    }

    func get(_ read: Read) async throws -> CJ {
        try Task.checkCancellation()
        let response = try await send(read)
        try Task.checkCancellation()
        if [429, 503].contains(response.status) {
            throw Throttled(seconds: min(253_402_300_799, max(5, response.retryAfter ?? 5)))
        }
        if (500...599).contains(response.status) { throw ComponentAdapterError.unavailable }
        try response.requireSuccess()
        guard response.status == 200, response.body.count <= 2_097_152,
              OAuthStandardService.isJSON(response),
              let result = try? ComponentJSONDocument.decode(response.body, path: "ga4", unsignedNumberKeys: ["rowCount"]),
              result["error"] == nil else { throw ComponentAdapterError.invalid }
        return result
    }

    private func admin(_ property: String?, accept: (CJ) throws -> Void) async throws {
        let path = property.map { "properties/\($0)/dataStreams" } ?? "accountSummaries"
        guard let url = URL(string: "https://analyticsadmin.googleapis.com/v1beta/" + path)
        else { throw ComponentAdapterError.denied }
        var pages = ServicePagination(initial: url, maxPages: 20)
        let base = URLQueryItem(name: "pageSize", value: "100")
        var query = [base]
        while true {
            let reply = try await get(property.map { .streams($0, query) } ?? .accounts(query))
            let key = property == nil ? "accountSummaries" : "dataStreams"
            guard let rows = (reply[key] ?? .array([])).arrayValue, rows.count <= 100
            else { throw ComponentAdapterError.invalid }
            for row in rows { try accept(row) }
            guard let next = reply["nextPageToken"], next != .string("") else { return }
            guard let token = next.stringValue, token.utf8.count <= 2048,
                  token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ComponentAdapterError.invalid }
            try pages.advance(cursor: token)
            query = [base, .init(name: "pageToken", value: token)]
        }
    }

    private func directory() async throws -> [CJ] {
        var accounts = Set<String>(), properties = Set<String>(), rows = [CJ]()
        try await admin(nil) { record in
            guard let account = record["account"]?.stringValue,
                  account.wholeMatch(of: #/accounts/[1-9][0-9]{0,18}/#) != nil,
                  accounts.insert(account).inserted,
                  let entries = (record["propertySummaries"] ?? .array([])).arrayValue
            else { throw ComponentAdapterError.invalid }
            let tenant = String(account.dropFirst("accounts/".count))
            guard record["name"] == nil || record["name"] == .string("accountSummaries/" + tenant)
            else { throw ComponentAdapterError.invalid }
            for item in entries {
                guard let name = item["property"]?.stringValue,
                      name.wholeMatch(of: #/properties/[1-9][0-9]{0,18}/#) != nil,
                      properties.insert(name).inserted else { throw ComponentAdapterError.invalid }
                if let parent = item["parent"] {
                    guard parent == .string(account) ||
                        (parent != .string(name) && parent.text.wholeMatch(of: #/properties/[1-9][0-9]{0,18}/#) != nil)
                    else { throw ComponentAdapterError.denied }
                }
                guard properties.count <= 5000 else { throw ComponentAdapterError.limit }
                let id = String(name.dropFirst("properties/".count))
                let resource = tenant + "/" + id
                if let selected = scope.resource, selected != resource { continue }
                rows.append(.object(["resource": .string(resource), "account": .string(tenant),
                    "property": .string(id), "accountName": .string(Self.label(record["displayName"]?.text ?? tenant)),
                    "propertyName": .string(Self.label(item["displayName"]?.text ?? id))]))
            }
        }
        return rows.sorted { ($0["resource"]?.text ?? "") < ($1["resource"]?.text ?? "") }
    }

    /// No navigation or network request uses the URI. A multi-domain, mixed
    /// app/web or unspecified stream is not proof of the selected site's host.
    private func website(_ property: String) async throws -> String? {
        var hosts = Set<String>(), streams = Set<String>(), ambiguous = false
        let prefix = "properties/\(property)/dataStreams/"
        try await admin(property) { row in
            guard let name = row["name"]?.stringValue, name.hasPrefix(prefix),
                  name.dropFirst(prefix.count).wholeMatch(of: /[1-9][0-9]{0,18}/) != nil,
                  streams.insert(name).inserted else { throw ComponentAdapterError.denied }
            guard row["type"] == .string("WEB_DATA_STREAM"),
                  let uri = row["webStreamData"]?["defaultUri"]?.stringValue,
                  uri.utf8.count <= 2048, !uri.contains("\\"), !uri.contains("%"),
                  let parts = URLComponents(string: uri), ["http", "https"].contains(parts.scheme ?? ""),
                  parts.port == nil, parts.user == nil, parts.password == nil, parts.query == nil,
                  parts.fragment == nil, ["", "/"].contains(parts.path), let host = parts.host?.lowercased(),
                  host.utf8.count <= 253, host.contains("."),
                  host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                      $0.wholeMatch(of: /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/) != nil
                  }) else { ambiguous = true; return }
            hosts.insert(host)
        }
        return !ambiguous && hosts.count == 1 ? hosts.first : nil
    }

    static func label(_ value: String) -> String {
        let clean = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(decoding: String(clean).utf8.prefix(100), as: UTF8.self)
    }
}
