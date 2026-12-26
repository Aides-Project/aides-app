import AidesCore
import Foundation

/// An independent, human-entered lookup. Never derive a query or ID from a
/// watchlist, a prior provider result, a URL or an opaque paging token.
struct TMDBRequest: Sendable {
    enum Lookup: Sendable {
        case search(String, Int)
        case detail(String, String)
    }
    private let lookup: Lookup
    private let language: String

    init(operation: String, input: CJ) throws {
        let invalid = ComponentAdapterError.invalid
        guard let fields = input.objectValue, fields.count == 3,
              let language = fields["language"]?.stringValue, ["en-US", "zh-CN"].contains(language)
        else { throw invalid }
        self.language = language
        switch operation {
        case "searchtitles":
            guard let spelling = fields["page"]?.stringValue, let page = Int(spelling),
                  String(page) == spelling, (1...500).contains(page),
                  let raw = fields["query"]?.stringValue, raw.unicodeScalars.count <= 120,
                  let title = Self.text(.string(raw), bytes: 480) else { throw invalid }
            lookup = .search(title, page)
        case "titledetails":
            guard let kind = fields["kind"]?.stringValue, ["movie", "tv"].contains(kind),
                  let id = fields["tmdbId"]?.stringValue, let number = Int32(id),
                  number > 0, String(number) == id else { throw invalid }
            lookup = .detail(kind, id)
        default: throw ComponentAdapterError.denied
        }
    }

    func fetch(exchange: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse) async throws -> CJ {
        try Task.checkCancellation()
        let response: ServiceResponse
        let languageItem = URLQueryItem(name: "language", value: language)
        do {
            switch lookup {
            case .search(let title, let page):
                response = try await exchange(["search", "multi"], [
                    .init(name: "query", value: title), .init(name: "page", value: String(page)),
                    .init(name: "include_adult", value: "false"), languageItem
                ])
            case .detail(let kind, let id):
                response = try await exchange([kind, id], [languageItem])
            }
        } catch let error as ServiceTransportError where error == .timeout || error == .connection {
            try Task.checkCancellation()
            return result("offline")
        }
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401, 403: throw ComponentAdapterError.denied
        case 404: return result("notFound")
        case 429: return result("rateLimited")
        case 500...599: return result("unavailable")
        default: throw ComponentAdapterError.failed
        }
        let invalid = ComponentAdapterError.invalid
        guard let body = try? ComponentJSONDocument.decode(response.body, path: "tmdb",
                unsignedNumberKeys: ["id", "page", "total_pages", "runtime", "number_of_seasons"]),
              body["success"] != .bool(false), body["status_code"] == nil else { throw invalid }
        switch lookup {
        case .detail(let kind, let id):
            guard body["id"]?.intValue.map({ String($0) }) == id,
                  body["media_type"] == nil || body["media_type"] == .string(kind) else { throw invalid }
            guard body["adult"] == .bool(false) else { throw ComponentAdapterError.denied }
            return result("ok", [try Self.row(body, kind: kind, detail: true)])
        case .search(_, let page):
            guard body["page"]?.intValue == page, let count = body["total_pages"]?.intValue, count >= 0,
                  let matches = body["results"]?.arrayValue, matches.count <= 20,
                  matches.isEmpty == (count < page) else { throw invalid }
            var seen = Set<String>()
            var rows = [CJ]()
            for match in matches {
                guard let kind = match["media_type"]?.stringValue else { throw invalid }
                if kind == "person" || match["adult"] == .bool(true) { continue }
                guard ["movie", "tv"].contains(kind), match["adult"] == .bool(false),
                      let id = match["id"]?.intValue, seen.insert(kind + "/" + String(id)).inserted
                else { throw invalid }
                rows.append(try Self.row(match, kind: kind, detail: false))
            }
            return result(rows.isEmpty ? "empty" : "ok", rows, next: page < min(count, 500) ? page + 1 : nil)
        }
    }

    private func result(_ status: String, _ rows: [CJ] = [], next: Int? = nil) -> CJ {
        var summary: [String:CJ] = ["source": .string("TMDB"), "status": .string(status)]
        if let next { summary["nextPage"] = .string(String(next)) }
        return .object(["summary": .array([.object(summary)]), "titles": .array(rows)])
    }

    private static func text(_ value: CJ?, bytes: Int) -> String? {
        guard let raw = value?.stringValue, raw.utf8.count <= bytes,
              raw.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func row(_ item: CJ, kind: String, detail: Bool) throws -> CJ {
        let movie = kind == "movie"
        guard let number = item["id"]?.intValue, (1...Int(Int32.max)).contains(number),
              let title = text(item[movie ? "title" : "name"], bytes: 256) ??
                text(item[movie ? "original_title" : "original_name"], bytes: 256)
        else { throw ComponentAdapterError.invalid }
        var fields: [String:CJ] = ["title": .string(title), "kind": .string(kind), "tmdbId": .string(String(number))]
        if let day = item[movie ? "release_date" : "first_air_date"]?.stringValue,
           day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil {
            let parts = day.split(separator: "-").compactMap { Int($0) }
            if parts.count == 3, parts[0] > 0,
               DateComponents(year: parts[0], month: parts[1], day: parts[2]).isValidDate(in: Calendar(identifier: .gregorian)) {
                fields["date"] = .string(day)
            }
        }
        if detail {
            if let value = item[movie ? "runtime" : "number_of_seasons"]?.intValue,
               (1...(movie ? 100_000 : 10_000)).contains(value) {
                fields[movie ? "minutes" : "seasons"] = .int(value)
            }
            if let overview = text(item["overview"], bytes: 4096) { fields["overview"] = .string(overview) }
        }
        return .object(fields)
    }
}
