import AidesCore
import Foundation

/// A failed envelope never contributes titles, progress or a continuation.
/// IDs and labels are projected independently from the provider's siteUrl.
struct AniListPage: Sendable {
    static let size = 10
    static let maximum = 20
    let status: String
    var rows: [CJ] = []
    var candidates: Set<Int> = []
    var more = false
    var retry: Int?

    func result(page: Int, next: String? = nil) -> CJ {
        var summary: [String:CJ] = ["status": .string(status), "source": .string("AniList"), "page": .string(String(page))]
        var fields: [String:CJ] = ["titles": .array(rows)]
        if let next {
            fields["next"] = .string(next)
            summary["next"] = .string(next)
        }
        if let retry { summary["retryAfter"] = .int(retry) }
        fields["summary"] = .array([.object(summary)])
        return .object(fields)
    }

    static func decode(_ response: ServiceResponse, page: Int, selected: Int? = nil,
                       previous: Set<Int> = []) throws -> Self {
        let invalid = ComponentAdapterError.invalid
        let delay = response.aniListDelay()
        switch response.status {
        case 200: break
        case 401: throw ComponentAdapterError.denied
        case 404 where selected != nil: return .init(status: "notFound")
        case 429, 503:
            return .init(status: "rateLimited", retry: delay)
        default: return .init(status: "unavailable")
        }
        guard response.body.count <= 2 << 20 else { throw ComponentAdapterError.limit }
        guard let root = try? ComponentJSONDocument.decode(response.body, path: "Anime", maxDepth: 18,
                unsignedNumberKeys: ["currentPage", "perPage", "id", "year", "seasonYear", "episodes"]) else { throw invalid }
        if let errors = root["errors"] {
            guard let list = errors.arrayValue else { throw invalid }
            if !list.isEmpty { return .init(status: root["data"]?.objectValue == nil ? "unavailable" : "partial") }
        }
        guard let data = root["data"]?.objectValue, data.count == 1 else { throw invalid }
        if let selected {
            guard let value = data["Media"] else { throw invalid }
            if value == .null { return .init(status: "notFound") }
            guard value["id"] == .int(selected) else { throw invalid }
            guard let row = try project(value, id: selected) else { return .init(status: "notFound") }
            return .init(status: "ok", rows: [row], retry: delay)
        }
        guard (1...maximum).contains(page), let value = data["Page"], let info = value["pageInfo"],
              info["currentPage"] == .int(page), info["perPage"] == .int(size),
              let hasNext = info["hasNextPage"]?.boolValue, let media = value["media"]?.arrayValue,
              media.count <= size, !media.isEmpty || !hasNext else { throw invalid }
        var ids = Set<Int>(), rows = [CJ]()
        for item in media {
            guard let id = item["id"]?.intValue, (1...2_147_483_647).contains(id) else { throw invalid }
            guard let row = try project(item, id: id) else { continue }
            guard !previous.contains(id), ids.insert(id).inserted else { throw ServiceTransportError.pagination }
            rows.append(row)
        }
        let atLimit = hasNext && page == maximum
        return .init(status: atLimit ? "limit" : rows.isEmpty ? "empty" : "ok",
                     rows: rows, candidates: ids, more: hasNext && !atLimit, retry: delay)
    }

    private static func project(_ item: CJ, id: Int) throws -> CJ? {
        guard item["type"] == .string("ANIME"), item["isAdult"] == .bool(false),
              let genres = item["genres"]?.arrayValue, genres.count <= 48,
              genres.allSatisfy({ genre in
                  guard let value = genre.stringValue, value.utf8.count <= 64 else { return false }
                  let code = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                  return !code.isEmpty && !["ecchi", "hentai", "adult"].contains(code)
              }) else { return nil }
        let invalid = ComponentAdapterError.invalid
        func number(_ raw: CJ?, in range: ClosedRange<Int>) throws -> String {
            guard let raw, raw != .null else { return "" }
            guard let value = raw.intValue, range.contains(value) else { throw invalid }
            return String(value)
        }
        func title(_ key: String) throws -> String {
            guard let raw = item["title"]?[key], raw != .null else { return "" }
            guard let text = raw.stringValue, text.utf8.count <= 512,
                  text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw invalid }
            return text.trimmingCharacters(in: .whitespaces)
        }
        func code(_ key: String, length: Int) throws -> String {
            guard let raw = item[key], raw != .null else { return "" }
            guard let value = raw.stringValue, value.utf8.count <= length,
                  value.wholeMatch(of: /[A-Z][A-Z0-9_]*/) != nil else { throw invalid }
            return value
        }
        let native = try title("native"), romaji = try title("romaji"), english = try title("english")
        guard let label = [native,romaji,english].first(where: { !$0.isEmpty }) else { return nil }
        let seasonYear = try number(item["seasonYear"], in: 1000...9999)
        let year = seasonYear.isEmpty ? try number(item["startDate"]?["year"], in: 1000...9999) : seasonYear
        return .object(["animeId": .string(String(id)), "title": .string(label), "native": .string(native),
                        "romaji": .string(romaji), "english": .string(english), "year": .string(year),
                        "season": .string(try code("season", length: 16)),
                        "format": .string(try code("format", length: 32)),
                        "status": .string(try code("status", length: 32)),
                        "episodes": .string(try number(item["episodes"], in: 1...999_999)),
                        "adaptedFrom": .string(try code("source", length: 64)),
                        "url": .string("https://anilist.co/anime/\(id)")])
    }
}
