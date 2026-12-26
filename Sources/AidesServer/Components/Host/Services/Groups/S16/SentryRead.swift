import AidesCore
import Foundation

struct SentryFailure: Error {
    let status: String
    var delay: Int?
}

/// A cursor is the only value from Link reused on a following page. Even a
/// valid next link is never followed directly or passed to a client.
struct SentryRead: Sendable {
    let scope: SentryScope
    let now: Date
    let send: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse

    var base: [String] { ["api", "0", "organizations", scope.org, "issues"] }
    var environment: URLQueryItem { .init(name: "environment", value: scope.environment) }
    var start: Date { now.addingTimeInterval(-Double(scope.days * 86400)) }

    func window(previous: Bool = false) -> [URLQueryItem] {
        let end = previous ? start : now
        let begin = end.addingTimeInterval(-Double(scope.days * 86400))
        return [environment, .init(name: "start", value: begin.ISO8601Format()),
                .init(name: "end", value: end.ISO8601Format())]
    }

    func result(_ status: String, items: [CJ] = [], fields: [String:CJ] = [:]) -> CJ {
        var value = fields
        value["source"] = .string("sentry")
        value["resource"] = .string(scope.resource)
        value["organization"] = .string(scope.org)
        value["project"] = .string(scope.project)
        value["environment"] = .string(scope.environment)
        value["days"] = .int(scope.days)
        value["start"] = .string(start.ISO8601Format())
        value["end"] = .string(now.ISO8601Format())
        value["fetched"] = .string(Date.now.ISO8601Format())
        value["status"] = .string(status)
        value["items"] = .array(items)
        return .object(value)
    }

    func get(_ path: [String], _ query: [URLQueryItem]) async throws -> (CJ, String?) {
        try Task.checkCancellation()
        let reply = try await send(path, query)
        try Task.checkCancellation()
        switch reply.status {
        case 200: break
        case 401, 403: throw SentryFailure(status: "forbidden")
        case 429, 503:
            throw SentryFailure(status: "rateLimited", delay: min(86400, max(5, reply.retryAfter ?? 30)))
        default: throw SentryFailure(status: "unavailable")
        }
        guard reply.body.count <= 1 << 20, OAuthStandardService.isJSON(reply) else { throw ComponentAdapterError.invalid }
        let bytes = Data(#"{"data":"#.utf8) + reply.body + Data("}".utf8)
        guard let doc = try? ComponentJSONDocument.decode(bytes, path: "sentry", maxDepth: 32,
                unsignedNumberKeys: ["lineNo", "colNo", "id", "organizationID", "projectID"]),
              doc.objectValue?.count == 1, let data = doc["data"],
              path == base ? data.arrayValue != nil : data.objectValue != nil,
              data["error"] == nil, data["detail"] == nil else { throw ComponentAdapterError.invalid }
        return (data, reply.headers["link"])
    }

    private func next(_ link: String, query: [URLQueryItem]) throws -> String? {
        let failure = ServiceTransportError.pagination
        let links = link.components(separatedBy: ",")
        guard links.count <= 2, link.utf8.count <= 8192 else { throw failure }
        var seen = Set<String>()
        var token: String?
        let endpoint = try ServiceEndpoint(official: SentryScope.origin)
        let path = try endpoint.url(segments: base, trailingSlash: true).path(percentEncoded: true)
        for item in links {
            let parts = item.components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let target = parts.first, target.hasPrefix("<"), target.hasSuffix(">") else { throw failure }
            var fields = [String:String]()
            for attr in parts.dropFirst() {
                let pair = attr.components(separatedBy: "=")
                guard pair.count == 2, ["rel", "results", "cursor"].contains(pair[0]),
                      fields[pair[0]] == nil, pair[1].count > 2, pair[1].hasPrefix("\""), pair[1].hasSuffix("\"")
                else { throw failure }
                fields[pair[0]] = String(pair[1].dropFirst().dropLast())
            }
            let raw = String(target.dropFirst().dropLast())
            guard let rel = fields["rel"], ["previous", "next"].contains(rel), seen.insert(rel).inserted,
                  let results = fields["results"], ["true", "false"].contains(results),
                  let url = try? endpoint.validate(raw), url.path(percentEncoded: true) == path,
                  let pairs = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            else { throw failure }
            var cursor: String?
            var keys = Set<String>()
            for pair in pairs where pair.name != "" || pair.value != nil {
                guard keys.insert(pair.name).inserted, let value = pair.value else { throw failure }
                if pair.name == "cursor" { cursor = value }
                else {
                    // URLComponents leaves form-encoded spaces as "+".
                    guard let expected = query.first(where: { $0.name == pair.name })?.value,
                          value == expected || value == expected.replacingOccurrences(of: " ", with: "+")
                    else { throw failure }
                }
            }
            guard let cursor, cursor.wholeMatch(of: /[0-9]{1,24}(?:\.[0-9]{1,12})?:[0-9]{1,10}:[01]/) != nil,
                  fields["cursor"] == nil || fields["cursor"] == cursor else { throw failure }
            if rel == "next", results == "true" { token = cursor }
        }
        guard seen.contains("next") else { throw failure }
        return token
    }

    func scan(previous: Bool = false) async throws -> (issues: [SentryIssue], partial: Bool) {
        var filter = "is:unresolved issue.category:error"
        if let version = scope.version { filter += " first-release:\"" + version + "\"" }
        let query = window(previous: previous) + [
            .init(name: "project", value: scope.project), .init(name: "shortIdLookup", value: "0"),
            .init(name: "query", value: filter), .init(name: "sort", value: "freq"),
            .init(name: "limit", value: "50"), .init(name: "collapse", value: "stats")
        ]
        var pages = ServicePagination(initial: try ServiceEndpoint(official: SentryScope.origin)
            .url(segments: base, query: query, trailingSlash: true), maxPages: 5)
        var ids = Set<String>()
        var issues = [SentryIssue]()
        var cursor: String?
        for page in 1...4 {
            let args = query + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
            let (body, link) = try await get(base, args)
            guard let rows = body.arrayValue, rows.count <= 50 else { throw ComponentAdapterError.invalid }
            for row in rows {
                let issue = try SentryIssue(row, scope: scope)
                guard ids.insert(issue.id).inserted else { throw ServiceTransportError.pagination }
                issues.append(issue)
            }
            guard let link else { return (issues, rows.count == 50) }
            guard let next = try next(link, query: query) else { return (issues, false) }
            guard !rows.isEmpty else { throw ServiceTransportError.pagination }
            try pages.advance(cursor: next)
            cursor = next
            if scope.operation == "issues", issues.count > scope.page * 10 { return (issues, page == 4) }
            if let target = scope.issue, ids.contains(target) { return (issues, false) }
        }
        return (issues, true)
    }

    func list() async throws -> CJ {
        let (issues, partial) = try await scan()
        let end = scope.page * 10
        let rows = issues.dropFirst(end - 10).prefix(10).map { CJ.object($0.fields) }
        var fields = [String:CJ]()
        if issues.count > end { fields["next"] = .string(String(scope.page + 1)) }
        return result(partial ? "partial" : rows.isEmpty ? "empty" : "ok", items: rows, fields: fields)
    }

    func trend() async throws -> CJ {
        let first = try await scan()
        guard !first.partial else { return result("partial") }
        let second = try await scan(previous: true)
        guard !second.partial else { return result("partial") }
        let current = first.issues.count, previous = second.issues.count
        return result("ok", items: [.object(["current": .int(current), "previous": .int(previous),
                                              "delta": .int(current - previous)])])
    }
}
