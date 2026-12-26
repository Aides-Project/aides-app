import AidesCore
import Foundation

/// These profiles never receive a credential, caller header, URL, script or
/// query document. The operation adapter binds each selector and cursor to
/// its request. This second boundary checks the final wire representation.
enum PublicCatalog {
    static let languages = ["en", "zh", "fr", "de", "ja", "es", "it", "pt", "ko", "ru"]
    static let agent = "Aides/0.8.3 (https://github.com/Aides-Project/aides-app)"
    static let headers = ["accept": "application/json", "user-agent": agent]
    static let hosts: [String: String] = {
        var result = ["www.wikidata.org": "wikidata", "collectionapi.metmuseum.org": "met",
                      "graphql.anilist.co": "anilist"]
        for lang in languages { result[lang + ".wikipedia.org"] = "wikipedia" }
        return result
    }()

    static func wikipedia(_ language: String, base: ServiceEndpoint) throws -> ServiceEndpoint {
        guard try base.url().absoluteString == "https://en.wikipedia.org", !base.privateNetwork,
              languages.contains(language) else { throw ComponentAdapterError.denied }
        return try ServiceEndpoint(official: "https://" + language + ".wikipedia.org")
    }

    static func check(_ plan: ServicePlan, endpoint: ServiceEndpoint, url: URL, limit: Int) throws {
        let denied = ComponentAdapterError.denied
        guard let profile = hosts[endpoint.authority], !endpoint.privateNetwork,
              !plan.mutating, endpoint.scheme == "https",
              let parts = URLComponents(url: try endpoint.validate(url.absoluteString), resolvingAgainstBaseURL: false)
        else { throw denied }
        guard (1...(profile == "anilist" ? 2 << 20 : 4 << 20)).contains(limit) else {
            throw ComponentAdapterError.limit
        }
        if profile == "anilist" {
            guard parts.query == nil, parts.path.isEmpty, plan.method == "POST", plan.headers == AniListRead.headers,
                  let body = plan.body, AniListRead.accepts(body) else { throw denied }
            return
        }
        guard plan.method == "GET", plan.headers == headers, plan.body == nil else { throw denied }
        var q = [String: String]()
        for item in parts.queryItems ?? [] {
            guard let value = item.value, !value.isEmpty, value.utf8.count <= 512,
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  q.updateValue(value, forKey: item.name) == nil else { throw denied }
        }
        if profile == "met" {
            guard validCollection(parts.percentEncodedPath, q) else { throw denied }
        } else {
            guard parts.percentEncodedPath == "/w/api.php", q.removeValue(forKey: "format") == "json",
                  profile == "wikipedia" ? validArticle(q) : validEntity(q) else { throw denied }
        }
    }

    private static func number(_ text: String?, _ bounds: ClosedRange<Int>) -> Bool {
        guard let text, let value = Int(text), String(value) == text else { return false }
        return bounds.contains(value)
    }

    private static func validArticle(_ q: [String: String]) -> Bool {
        var q = q
        guard q.removeValue(forKey: "action") == "query", q.removeValue(forKey: "formatversion") == "2" else { return false }
        if let keyword = q.removeValue(forKey: "srsearch") {
            if let cursor = q.removeValue(forKey: "continue") {
                guard cursor.utf8.count <= 128, number(q.removeValue(forKey: "sroffset"), 1...1000) else { return false }
            }
            return keyword.utf8.count <= 200 && q == ["list": "search", "srnamespace": "0",
                "srlimit": "10", "srprop": "snippet", "srinfo": "totalhits"]
        }
        return number(q.removeValue(forKey: "pageids"), 1...9_999_999_999) &&
            q == ["prop": "extracts|revisions|pageprops", "redirects": "1", "exintro": "1",
                  "explaintext": "1", "rvprop": "ids|timestamp", "ppprop": "wikibase_item|disambiguation",
                  "meta": "siteinfo", "siprop": "rightsinfo"]
    }

    private static func validEntity(_ q: [String: String]) -> Bool {
        var q = q
        switch q.removeValue(forKey: "action") {
        case "wbsearchentities":
            if let cursor = q.removeValue(forKey: "continue"), !number(cursor, 1...1000) { return false }
            guard let keyword = q.removeValue(forKey: "search"), keyword.utf8.count <= 200,
                  let lang = q.removeValue(forKey: "language"), languages.contains(lang) else { return false }
            return q == ["uselang": lang, "type": "item", "limit": "10"]
        case "wbgetentities":
            return q.removeValue(forKey: "ids")?.wholeMatch(of: /Q[1-9][0-9]{0,11}/) != nil &&
                q == ["props": "info|labels|descriptions|sitelinks|claims", "redirects": "no",
                      "languages": languages.joined(separator: "|"),
                      "sitefilter": languages.map { $0 + "wiki" }.joined(separator: "|")]
        default: return false
        }
    }

    private static func validCollection(_ path: String, _ q: [String: String]) -> Bool {
        if path == "/public/collection/v1/departments" ||
            path.wholeMatch(of: /\/public\/collection\/v1\/objects\/[1-9][0-9]{0,9}/) != nil { return q.isEmpty }
        guard path == "/public/collection/v1.1/search",
              !Set(q.keys).isDisjoint(with: ["q", "departmentId", "medium", "dateBegin", "hasImages"]),
              number(q["offset"], 0...9999), number(q["limit"], 1...500),
              (Int(q["offset"] ?? "") ?? 0) + (Int(q["limit"] ?? "") ?? 0) <= 10_000 else { return false }
        for (name, value) in q {
            switch name {
            case "q", "offset", "limit", "medium", "geoLocation": break
            case "hasImages", "isHighlight", "title", "tags", "artistOrCulture", "isOnView":
                guard ["true", "false"].contains(value) else { return false }
            case "departmentId": guard number(value, 1...9999) else { return false }
            case "dateBegin", "dateEnd": guard number(value, -1_000_000...9999) else { return false }
            default: return false
            }
        }
        return (q["dateBegin"] == nil) == (q["dateEnd"] == nil)
    }
}
