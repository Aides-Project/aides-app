import AidesCore
import Foundation

/// An API-key search cannot borrow the private YouTube channel's OAuth grant.
enum EcoN12b: ServiceAdapter {
    static let origin = "https://youtube.googleapis.com"
    static let routes = [
        ServiceRoute(profile: "youtubepublic", operation: "search", action: "read", origin: origin,
                     endpoint: .official(origin + "/youtube/v3"), methods: ["token"], scopes: ["search"],
                     callers: ["view"], inputs: ["query", "pageToken"], requiresResource: false, uses: [.display])
    ]

    static func execute(_ session: ServiceSession) async throws -> CJ {
        let request = session.request
        let account = try session.principal()
        guard request.binding.entry == "youtubepublic", request.selector == nil,
              request.caller == "view", request.action == "read",
              request.operation["connection"] == .string("youtubepublic"),
              account.entry == "youtubepublic", account.declaration == account.entry,
              account.method == "token", account.origin == origin, account.scopes == ["search"]
        else { throw ComponentAdapterError.denied }
        return try await YouTubePublicSearch { path, query in
            try await session.send(.get, path: path, query: query, limit: 128 * 1024)
        }.page(request.input)
    }
}

/// Each request fetches one page, in YouTube order. No media, follow-up
/// lookups, background requests, or durable page state.
struct YouTubePublicSearch: Sendable {
    let read: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse

    func page(_ input: CJ) async throws -> CJ {
        guard let fields = input.objectValue, fields.keys.allSatisfy({ ["query", "pageToken"].contains($0) }),
              let query = fields["query"]?.stringValue, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              query.count <= 160, query.utf8.count <= 1024, query.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        var parameters: [URLQueryItem] = [
            .init(name: "part", value: "snippet"),
            .init(name: "type", value: "video"),
            .init(name: "maxResults", value: "10"),
            .init(name: "q", value: query),
            .init(name: "fields", value: "nextPageToken,items(id(kind,videoId),snippet(title,channelId,channelTitle,publishedAt))")
        ]
        let cursor = try Self.token(fields["pageToken"])
        if let cursor { parameters.append(.init(name: "pageToken", value: cursor)) }
        try Task.checkCancellation()
        let response: ServiceResponse
        do {
            response = try await read(["search"], parameters)
        } catch ServiceTransportError.timeout {
            return Self.result("timeout")
        } catch ServiceTransportError.connection {
            return Self.result("offline")
        }
        try Task.checkCancellation()
        let body = OAuthStandardService.isJSON(response)
            ? try? ComponentJSONDocument.decode(response.body, path: "youtube-search") : nil
        let reason = body?["error"]?["errors"]?.arrayValue?.first?["reason"]?.stringValue ?? ""
        switch response.status {
        case 200: break
        case 429: return Self.result("rateLimited", retry: response.retryAfter)
        case 400, 401, 403:
            if ["quotaExceeded", "dailyLimitExceeded", "rateLimitExceeded", "userRateLimitExceeded"].contains(reason) {
                return Self.result("rateLimited", retry: response.retryAfter)
            }
            if reason == "invalidPageToken" { return Self.result("invalidPage") }
            return Self.result("restricted")
        case 408, 504: return Self.result("timeout")
        case 500...599: return Self.result("unavailable", retry: response.retryAfter)
        default: throw ComponentAdapterError.failed
        }
        guard let body, body["error"] == nil, let rows = body["items"]?.arrayValue, rows.count <= 10
        else { throw ComponentAdapterError.invalid }
        let next = try Self.token(body["nextPageToken"])
        if let next, next == cursor { throw ServiceTransportError.pagination }
        let result = Self.result(rows.isEmpty ? "empty" : "ok", rows: try rows.map(Self.video), next: next)
        guard try JSONEncoder.sortedComponent(result).count <= 32 * 1024 else { throw ComponentAdapterError.limit }
        return result
    }

    private static func token(_ value: CJ?) throws -> String? {
        guard let value else { return nil }
        guard let token = value.stringValue, token.wholeMatch(of: /[A-Za-z0-9_-]{1,512}={0,2}/) != nil,
              token.utf8.count <= 512 else { throw ComponentAdapterError.invalid }
        return token
    }

    private static func video(_ row: CJ) throws -> CJ {
        guard row["id"]?["kind"] == .string("youtube#video"),
              let id = row["id"]?["videoId"]?.stringValue, id.wholeMatch(of: /[A-Za-z0-9_-]{11}/) != nil,
              let snippet = row["snippet"],
              let channel = snippet["channelId"]?.stringValue, channel.wholeMatch(of: /UC[A-Za-z0-9_-]{22}/) != nil,
              let title = snippet["title"]?.stringValue, (1...1024).contains(title.utf8.count),
              let publisher = snippet["channelTitle"]?.stringValue, (1...512).contains(publisher.utf8.count),
              let published = snippet["publishedAt"]?.stringValue,
              published.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z/) != nil,
              (try? Date(published, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: published.contains(".")))) != nil
        else { throw ComponentAdapterError.invalid }
        return .object(["videoId": .string(id), "title": .string(title), "channelId": .string(channel),
                        "channelTitle": .string(publisher), "publishedAt": .string(published),
                        "url": .string("https://www.youtube.com/watch?v=" + id)])
    }

    private static func result(_ status: String, rows: [CJ] = [], next: String? = nil, retry: Int? = nil) -> CJ {
        var summary: [String:CJ] = ["status": .string(status)]
        if let retry { summary["retryAfter"] = .int(retry) }
        var output: [String:CJ] = ["summary": .array([.object(summary)]), "items": .array(rows)]
        if let next { output["nextPageToken"] = .string(next) }
        return .object(output)
    }
}
