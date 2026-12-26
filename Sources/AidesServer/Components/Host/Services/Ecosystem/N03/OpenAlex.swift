import AidesCore
import Foundation

/// One explicit page per approval. A citation query resolves the exact DOI
/// first. No API key is read or forwarded by this type.
struct OpenAlex: Sendable {
    let read: @Sendable (String, [URLQueryItem]) async throws -> ServiceResponse
    typealias Fields = [String: CJ]
    static let invalid = ComponentAdapterError.invalid
    static let columns = "id,doi,title,authorships,primary_location,publication_date,created_date,updated_date,is_retracted"

    static func doi(_ text: String) throws -> String {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["doi:", "https://doi.org/", "http://doi.org/", "https://dx.doi.org/", "http://dx.doi.org/"]
            where value.hasPrefix(prefix) {
            value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        // Avoid interpolation of OpenAlex filter separators and operators.
        guard value.wholeMatch(of: /10\.[0-9]{4,9}\/[a-z0-9._;()\/-]{1,200}/) != nil,
              !value.split(separator: "/", omittingEmptySubsequences: false).contains(where: { ["", ".", ".."].contains($0) })
        else { throw invalid }
        return value
    }

    static func identifier(_ row: CJ, author: Bool = false) throws -> String {
        let prefix = "https://openalex.org/"
        guard let link = row["id"]?.stringValue, link.hasPrefix(prefix) else { throw invalid }
        let id = String(link.dropFirst(prefix.count))
        guard id.first == (author ? "A" : "W"), id.wholeMatch(of: /[WA][1-9][0-9]{0,18}/) != nil
        else { throw invalid }
        return id
    }

    static func date(_ day: String) throws -> String {
        guard day.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil,
              let date = try? Date(day + "T00:00:00Z", strategy: .iso8601),
              date.ISO8601Format().hasPrefix(day) else { throw invalid }
        return day
    }

    static func parameters(_ input: CJ) throws -> [String:String] {
        guard let fields = input.objectValue, fields.values.allSatisfy({ $0.stringValue != nil })
        else { throw invalid }
        var result = [String:String]()
        for (key, value) in fields {
            let raw = value.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty { continue }
            guard raw.rangeOfCharacter(from: .controlCharacters) == nil else { throw invalid }
            switch key {
            case "query": guard raw.count <= 180 else { throw invalid }
            case "author": guard raw.wholeMatch(of: /A[1-9][0-9]{0,18}/) != nil else { throw invalid }
            case "year": guard raw.wholeMatch(of: /[12][0-9]{3}/) != nil else { throw invalid }
            case "since", "until": _ = try date(raw)
            case "doi": result[key] = try doi(raw); continue
            case "mode": guard ["search","lookup","cites"].contains(raw) else { throw invalid }
            case "cursor": try validateCursor(raw)
            default: throw invalid
            }
            result[key] = raw
        }
        return result
    }

    static func validateCursor(_ value: String) throws {
        guard value.wholeMatch(of: /[A-Za-z0-9+\/_=-]{1,1024}/) != nil else { throw invalid }
    }

    private func page(_ endpoint: String, _ parameters: [String:String], limit: Int) async throws -> CJ {
        var query = parameters
        query["per_page"] = String(limit)
        try Task.checkCancellation()
        let response = try await read(endpoint, query.sorted { $0.key < $1.key }.map {
            URLQueryItem(name: $0.key, value: $0.value)
        })
        switch response.status {
        case 401, 403: throw ComponentAdapterError.denied
        case 429: throw OpenAlexIssue.quota(min(86_400, max(1, response.retryAfter ?? 60)))
        case 500...599: throw OpenAlexIssue.unavailable
        case 200: break
        default: throw Self.invalid
        }
        let root = try ComponentJSONDocument.decode(response.body, path: "openalex")
        guard let rows = root["results"]?.arrayValue, rows.count <= limit,
              let total = root["meta"]?["count"]?.intValue, total >= rows.count,
              root["meta"]?["timed_out"] == nil || root["meta"]?["timed_out"]?.boolValue != nil
        else { throw Self.invalid }
        return root
    }

    func run(_ input: CJ, operation: String, compact: Bool = false) async throws -> CJ {
        let p = try Self.parameters(input)
        if operation == "authors" {
            guard let query = p["query"], p.count == 1 else { throw Self.invalid }
            let root = try await page("authors", ["search": query, "select":"id,display_name,orcid"], limit: 5)
            let items: [CJ] = try (root["results"]?.list ?? []).map { row in
                let id = try Self.identifier(row, author: true)
                guard let name = row["display_name"]?.stringValue, !name.isEmpty else { throw Self.invalid }
                var item: Fields = ["id": .string(id), "name": .string(String(name.prefix(160))),
                                    "url": .string("https://openalex.org/" + id)]
                if let orcid = row["orcid"]?.stringValue, orcid.wholeMatch(of: /https:\/\/orcid\.org\/[0-9X-]{19}/) != nil {
                    item["orcid"] = .string(orcid)
                }
                return .object(item)
            }
            return Self.result(items, root: root)
        }
        let keyed = operation == "cursor"
        guard keyed || (["works", "latest"].contains(operation) && p["cursor"] == nil)
        else { throw Self.invalid }
        let mode = p["mode"] ?? "search"
        guard (mode == "search") == (p["doi"] == nil), p["year"] == nil || (p["since"] == nil && p["until"] == nil),
              (p["since"] ?? "") <= (p["until"] ?? "9999-12-31") else { throw Self.invalid }
        var filters = [String]()
        if let year = p["year"] { filters.append("publication_year:" + year) }
        if let author = p["author"] { filters.append("author.id:" + author) }
        if let since = p["since"] { filters.append("from_publication_date:" + since) }
        if let until = p["until"] { filters.append("to_publication_date:" + until) }
        var parameters = ["select": Self.columns, "sort": "publication_date:desc"]
        if let query = p["query"] { parameters["search"] = query }
        var cited: String?
        if let doi = p["doi"] {
            if mode == "lookup" {
                guard filters.isEmpty, p["query"] == nil else { throw Self.invalid }
                filters.append("doi:" + doi)
            } else {
                let root = try await page("works", ["filter":"doi:" + doi, "select":"id,doi"], limit: 2)
                guard root["meta"]?["timed_out"] != .bool(true), root["meta"]?["count"] == .int(1),
                      root["results"]?.list.count == 1, let match = root["results"]?.list.first,
                      try Self.doi(match["doi"]?.text ?? "") == doi
                else { return Self.result([], status: "unresolved") }
                let id = try Self.identifier(match)
                filters.append("cites:" + id)
                cited = id
            }
        }
        guard !filters.isEmpty || p["query"] != nil else { throw Self.invalid }
        if !filters.isEmpty { parameters["filter"] = filters.joined(separator: ",") }
        if keyed { parameters["cursor"] = p["cursor"] ?? "*" }
        let limit = operation == "latest" ? 3 : 5
        let root = try await page("works", parameters, limit: limit)
        var seen = Set<String>()
        var items = [CJ]()
        var shortened = false
        for row in root["results"]?.list ?? [] {
            let id = try Self.identifier(row)
            if mode == "lookup" {
                guard try Self.doi(row["doi"]?.text ?? "") == p["doi"] else { throw Self.invalid }
            }
            guard seen.insert(id).inserted else { shortened = true; continue }
            let item = try Self.work(row, id: id, compact: compact, widget: operation == "latest")
            if item["title"] == nil || item["published"] == nil ||
                (!compact && operation != "latest" && (row["doi"]?.stringValue != nil && item["doi"] == nil)) ||
                ["title", "authors", "journal"].contains(where: { item[$0]?.stringValue?.hasSuffix("…") == true }) {
                shortened = true
            }
            items.append(item)
        }
        var next: String?
        if keyed, !items.isEmpty, let token = root["meta"]?["next_cursor"], token != .null {
            guard let value = token.stringValue else { throw Self.invalid }
            try Self.validateCursor(value)
            guard value != p["cursor"] else { throw ServiceTransportError.pagination }
            next = value
        }
        let result = Self.result(items, root: root, status: shortened ? "partial" : nil, next: next, cited: cited)
        guard try JSONEncoder.sortedComponent(result).count <= (compact ? 8192 : 32768)
        else { throw ComponentAdapterError.limit }
        return result
    }

    static func result(_ items: [CJ], root: CJ? = nil, status: String? = nil, next: String? = nil,
                       cited: String? = nil, retry: Int? = nil) -> CJ {
        let count = root?["meta"]?["count"]?.intValue
        let partial = root?["meta"]?["timed_out"] == .bool(true) || next != nil || (count ?? 0) > items.count
        let state = status ?? (partial ? "partial" : items.isEmpty ? "empty" : "ok")
        var meta: Fields = ["status": .string(state), "source": .string("OpenAlex"),
                            "fetched": .string(Date.now.ISO8601Format())]
        if let count { meta["total"] = .int(count) }
        if let next { meta["next"] = .string(next) }
        if let cited { meta["cited"] = .string(cited) }
        if let retry { meta["retryAfter"] = .int(retry) }
        return .object(["items": .array(items), "coverage": .array([.object(meta)]), "status": .string(state),
                        "asOf": meta["fetched"] ?? .null])
    }

    static func work(_ row: CJ, id: String, compact: Bool, widget: Bool) throws -> CJ {
        func clean(_ value: String?, _ maxBytes: Int) -> String? {
            guard let value, !value.isEmpty else { return nil }
            let text = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty, text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            if text.utf8.count <= maxBytes { return text }
            var prefix = text.utf8.prefix(maxBytes - 3)
            while !prefix.isEmpty, String(bytes: prefix, encoding: .utf8) == nil { prefix = prefix.dropLast() }
            return String(decoding: prefix, as: UTF8.self) + "…"
        }
        let link = "https://openalex.org/" + id
        var item: Fields = ["id": .string(id), "provider": .string("OpenAlex"), "url": .string(link)]
        if let title = clean(row["title"]?.stringValue, compact ? 340 : 580) { item["title"] = .string(title) }
        if let value = row["publication_date"]?.stringValue { item["published"] = .string(try date(value)) }
        if let value = row["is_retracted"]?.boolValue { item["retracted"] = .bool(value) }
        if widget { return .object(item) }
        if let value = row["doi"]?.stringValue, let canonical = try? doi(value) { item["doi"] = .string(canonical) }
        if let value = clean(row["primary_location"]?["source"]?["display_name"]?.stringValue, compact ? 90 : 160) {
            item["journal"] = .string(value)
        }
        let authors = row["authorships"]?.list.compactMap { $0["author"]?["display_name"]?.stringValue } ?? []
        let names = authors.prefix(5).joined(separator: ", ") + (authors.count > 5 ? " et al." : "")
        if let value = clean(names, compact ? 110 : 210) { item["authors"] = .string(value) }
        if !compact {
            if item["title"] != nil {
                item["record"] = .string(String(decoding: try JSONEncoder.sortedComponent(.object(item)), as: UTF8.self))
            }
            let parts = ["authors","title","journal","published"].compactMap { item[$0]?.stringValue }
            let location = item["doi"]?.stringValue.map { "https://doi.org/" + $0 } ?? link
            item["citation"] = .string((parts + [location]).joined(separator: ". "))
        }
        if let value = row["created_date"]?.stringValue { item["indexed"] = .string(try date(String(value.prefix(10)))) }
        if let value = clean(row["updated_date"]?.stringValue, 48) { item["updated"] = .string(value) }
        return .object(item)
    }
}

enum OpenAlexIssue: Error, Equatable {
    case quota(Int), unavailable
}
