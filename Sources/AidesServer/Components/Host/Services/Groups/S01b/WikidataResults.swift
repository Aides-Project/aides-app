import AidesCore
import Foundation

extension WikidataQuery {
    static func plain(_ text: String) -> String {
        text.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
    }

    func read(_ get: @Sendable ([String], [URLQueryItem]) async throws -> ServiceResponse) async throws -> CJ {
        try Task.checkCancellation()
        let response: ServiceResponse
        do { response = try await get(Self.path, parameters) }
        catch ServiceTransportError.timeout { try Task.checkCancellation(); return result("timeout") }
        catch ServiceTransportError.connection { try Task.checkCancellation(); return result("offline") }
        try Task.checkCancellation()
        switch response.status {
        case 200: break
        case 401,403: throw ComponentAdapterError.denied
        case 429,503: return result("rateLimited", retry: max(5, min(response.retryAfter ?? 5, 253_402_300_799)))
        case 408: return result("timeout")
        case 500...599,404: return result("unavailable")
        default: throw ComponentAdapterError.failed
        }
        guard response.body.count <= Self.limit else { throw ComponentAdapterError.limit }
        guard let root = try? ComponentJSONDocument.decode(response.body, path: "Wikidata", maxDepth: 24,
                    unsignedNumberKeys: ["search-continue","lastrevid","success","precision"]) else {
            throw ComponentAdapterError.invalid
        }
        if let error = root["error"]?["code"]?.stringValue {
            if ["readapidenied","permissiondenied"].contains(error) { throw ComponentAdapterError.denied }
            return result("unavailable")
        }
        guard root["success"] == .int(1), root["error"] == nil, root["warnings"] == nil else {
            throw ComponentAdapterError.invalid
        }
        let output = try qid.map { try entity(root, id: $0) } ?? search(root)
        try Task.checkCancellation()
        guard try JSONEncoder().encode(output).count <= (agent ? 32 : 512) << 10 else {
            throw ComponentAdapterError.limit
        }
        return output
    }

    private func result(_ status: String, items: [CJ] = [], labels: [CJ] = [], claims: [CJ] = [],
                        next: String? = nil, retry: Int? = nil) -> CJ {
        var summary: [String:CJ] = ["source":.string("wikidata"), "language":.string(language),
            "status":.string(status), "fetched":.string(Date.now.ISO8601Format())]
        if let next { summary["next"] = .string(next) }
        if let retry { summary["retryAfter"] = .int(retry) }
        var fields = summary
        if !agent { fields["summary"] = .array([.object(summary)]) }
        fields["items"] = .array(items)
        if qid != nil {
            fields["labels"] = .array(labels)
            fields["claims"] = .array(claims)
            if !agent, let item = items.first {
                fields["favoriteTitle"] = item["title"]
                fields["favoriteID"] = item["qid"]
                fields["favoriteRevision"] = item["revision"]
                fields["favoriteURL"] = item["permalink"]
                fields["favoriteCitation"] = item["citation"]
            }
        }
        return .object(fields)
    }

    private func text(_ raw: CJ?, limit: Int = 1024) throws -> String {
        guard let raw else { return "" }
        guard let value = raw.stringValue, value.utf8.count <= limit else { throw ComponentAdapterError.invalid }
        return Self.plain(value)
    }

    private func search(_ root: CJ) throws -> CJ {
        guard let keyword, root["searchinfo"]?["search"] == .string(keyword),
              let rows = root["search"]?.arrayValue, rows.count <= 10 else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        var items = [CJ]()
        for row in rows {
            guard let id = row["id"]?.stringValue, Self.validID(id), seen.insert(id).inserted,
                  row["title"] == .string(id) else { throw ComponentAdapterError.invalid }
            let title = try text(row["label"])
            let match = row["match"]
            items.append(.object(["qid":.string(id), "title":.string(title.isEmpty ? id : title),
                "url":.string("https://www.wikidata.org/wiki/" + id),
                "description":.string(agent ? "" : try text(row["description"], limit: 2048)),
                "match":.string(agent ? "" : try text(match?["text"])),
                "matchLanguage":.string(try text(match?["language"], limit: 32))]))
        }
        let token = try root["search-continue"].map { try next($0) }
        return result(items.isEmpty ? "empty" : "ok", items: items, next: token)
    }

    private func entity(_ root: CJ, id: String) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        guard let entities = root["entities"]?.objectValue, entities.count == 1, let entity = entities[id],
              entity["id"] == .string(id) else { throw invalid }
        if entity["missing"] != nil { return result("missing") }
        guard entity["type"] == .string("item"), entity["redirects"] == nil,
              let version = entity["lastrevid"]?.intValue, (1...9_007_199_254_740_991).contains(version),
              let stamp = entity["modified"]?.stringValue, stamp.utf8.count <= 32,
              (try? Date(stamp, strategy: .iso8601)) != nil, let claims = entity["claims"],
              let titles = entity["labels"], let details = entity["descriptions"], let sites = entity["sitelinks"]
        else { throw invalid }
        let names = try WikidataStatements.map(titles)
        let descriptions = try WikidataStatements.map(details)
        let links = try WikidataStatements.map(sites)
        var rows = [CJ]()
        var labels = [String:String]()
        for code in PublicCatalog.languages {
            let site = code + "wiki"
            guard names[code] == nil || names[code]?["language"] == .string(code),
                  descriptions[code] == nil || descriptions[code]?["language"] == .string(code),
                  links[site] == nil || links[site]?["site"] == .string(site) else { throw invalid }
            let title = try text(names[code]?["value"])
            labels[code] = title
            if agent && ![language,"en","zh"].contains(code) { continue }
            let description = agent ? "" : try text(descriptions[code]?["value"], limit: 2048)
            let article = agent ? "" : try text(links[site]?["title"])
            guard !title.isEmpty || !description.isEmpty || !article.isEmpty else { continue }
            var url = ""
            if !article.isEmpty {
                var target = URLComponents()
                target.scheme = "https"
                target.host = code + ".wikipedia.org"
                target.path = "/w/index.php"
                target.queryItems = [URLQueryItem(name:"title", value:article)]
                guard let link = target.string else { throw invalid }
                url = link.replacingOccurrences(of: "+", with: "%2B")
            }
            rows.append(.object(["language":.string(code), "title":.string(title), "description":.string(description),
                                 "article":.string(article), "url":.string(url)]))
        }
        let title = labels[language].flatMap { $0.isEmpty ? nil : $0 } ?? id
        let permalink = "https://www.wikidata.org/w/index.php?title=\(id)&oldid=\(version)"
        let citation = "\(title) (\(id)). Wikidata, CC0 1.0 · \(stamp) · \(permalink)"
        let item: CJ = .object(["qid":.string(id), "title":.string(title),
            "description":.string(agent ? "" : try text(descriptions[language]?["value"], limit: 2048)),
            "url":.string("https://www.wikidata.org/wiki/" + id), "revision":.string(String(version)),
            "timestamp":.string(stamp), "permalink":.string(permalink), "license":.string("CC0 1.0"),
            "licenseURL":.string("https://creativecommons.org/publicdomain/zero/1.0/"), "citation":.string(citation),
            "english":.string(labels["en"] ?? ""), "chinese":.string(labels["zh"] ?? "")])
        let projection = try WikidataStatements(claims, qid: id, agent: agent)
        return result(projection.partial ? "partial" : "ok", items: [item], labels: rows, claims: projection.rows)
    }
}
