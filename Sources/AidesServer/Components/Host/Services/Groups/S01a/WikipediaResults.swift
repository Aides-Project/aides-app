import AidesCore
import Foundation

extension WikipediaQuery {
    typealias Fields = [String:CJ]

    func run(read: @Sendable (String, [URLQueryItem]) async throws -> ServiceResponse) async throws -> CJ {
        let response: ServiceResponse
        try Task.checkCancellation()
        do {
            response = try await read(language, items)
            try Task.checkCancellation()
        } catch ServiceTransportError.timeout {
            return result("timeout")
        } catch ServiceTransportError.connection {
            return result("offline")
        } catch ComponentAdapterError.unavailable {
            return result("unavailable")
        }
        switch response.status {
        case 401, 403: throw ComponentAdapterError.denied
        case 429, 503:
            return result("rateLimited", retry: min(253_402_300_799, max(5, response.retryAfter ?? 5)))
        case 404: return result("missing")
        case 500...599: return result("unavailable")
        case 200: break
        default: throw ComponentAdapterError.invalid
        }
        guard response.body.count <= 2 << 20 else { throw ComponentAdapterError.limit }
        let root = try ComponentJSONDocument.decode(response.body, path: "wikipedia",
            unsignedNumberKeys: ["pageid", "revid", "ns", "totalhits", "sroffset"])
        guard root["error"] == nil, root["warnings"] == nil, root["errors"] == nil else {
            return result("unavailable")
        }
        guard let query = root["query"], root["batchcomplete"] == .bool(true) else {
            throw ComponentAdapterError.invalid
        }
        if let pageID { return try article(query, requested: pageID) }
        return try candidates(query, continuation: root["continue"])
    }

    private func result(_ status: String, rows: [CJ] = [], total: Int? = nil,
                        cursor: String? = nil, retry: Int? = nil) -> CJ {
        var output: Fields = ["source":.string("wikipedia"), "language":.string(language),
                              "fetched":.string(Date.now.ISO8601Format()), "status":.string(status)]
        if let cursor { output["next"] = .string(cursor) }
        if let retry { output["retryAfter"] = .number(Double(retry)) }
        if !agent {
            output["summary"] = .array([.object(output)])
            // These are proposed bookmark fields, not a write or permission to
            // store the extract. Saving is a separately authorized local action.
            if status == "ok", pageID != nil, let row = rows.first {
                for (target, field) in [("Title","title"), ("ID","pageid"), ("Revision","revision"),
                                         ("URL","permalink"), ("Citation","citation")] {
                    output["favorite" + target] = row[field]
                }
            }
        }
        output["items"] = .array(rows)
        if let total { output["total"] = .number(Double(total)) }
        return .object(output)
    }

    private func title(_ field: CJ?) throws -> String {
        guard let text = field?.stringValue, !text.isEmpty, text.utf8.count <= 512,
              text.rangeOfCharacter(from: .controlCharacters) == nil else { throw ComponentAdapterError.invalid }
        return text
    }

    private func identity(_ row: CJ) throws -> (id: String, title: String, url: String) {
        guard let id = row["pageid"]?.intValue, (1...9_999_999_999).contains(id),
              row["ns"] == .number(0) else { throw ComponentAdapterError.invalid }
        return (String(id), try title(row["title"]), origin + "/?curid=\(id)")
    }

    private func candidates(_ query: CJ, continuation: CJ?) throws -> CJ {
        guard let rows = query["search"]?.arrayValue, rows.count <= 10,
              let total = query["searchinfo"]?["totalhits"]?.intValue,
              (rows.count...9_007_199_254_740_991).contains(total) else { throw ComponentAdapterError.invalid }
        var seen = Set<String>()
        let projected: [CJ] = try rows.map { row in
            let page = try identity(row)
            guard seen.insert(page.id).inserted else { throw ComponentAdapterError.invalid }
            var snippet = ""
            // No remote HTML parser or attributed-string network loads.
            if !agent, let text = row["snippet"]?.stringValue, text.utf8.count <= 8192 {
                let plain = text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#039;", with: "'")
                    .replacingOccurrences(of: "&amp;", with: "&")
                snippet = String(plain.prefix(512))
            }
            return .object(["pageid":.string(page.id), "title":.string(page.title),
                            "url":.string(page.url), "snippet":.string(snippet)])
        }
        return result(rows.isEmpty ? "empty" : "ok", rows: projected, total: total,
                      cursor: try continuation.flatMap { try next($0) })
    }

    private func redirect(_ query: CJ, requested: String, id: String, target: String) throws -> String {
        let invalid = ComponentAdapterError.invalid
        guard let redirects = query["redirects"] else {
            guard requested == id else { throw invalid }
            return ""
        }
        guard let steps = redirects.arrayValue, (1...10).contains(steps.count),
              requested != id, let first = steps.first else { throw invalid }
        let original = try title(first["from"])
        var seen = Set([original])
        var current = original
        for step in steps {
            let destination = try title(step["to"])
            guard step["from"] == .string(current), seen.insert(destination).inserted else { throw invalid }
            current = destination
        }
        guard current == target else { throw invalid }
        return original
    }

    private func article(_ query: CJ, requested: String) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        guard let pages = query["pages"]?.arrayValue, pages.count == 1, let row = pages.first else { throw invalid }
        if row["missing"] == .bool(true) || row["invalid"] == .bool(true) { return result("missing") }
        let page = try identity(row)
        let original = try redirect(query, requested: requested, id: page.id, target: page.title)
        guard let revisions = row["revisions"]?.arrayValue, revisions.count == 1, let revision = revisions.first,
              let rev = revision["revid"]?.intValue, (1...9_007_199_254_740_991).contains(rev),
              let timestamp = revision["timestamp"]?.stringValue,
              let time = try? Date(timestamp, strategy: .iso8601), time.ISO8601Format() == timestamp,
              let rights = query["rightsinfo"], let license = rights["text"]?.stringValue,
              !license.isEmpty, license.utf8.count <= 256, license.rangeOfCharacter(from: .controlCharacters) == nil,
              let link = rights["url"]?.stringValue,
              link.wholeMatch(of: #/https://creativecommons\.org/licenses/by-sa/[0-9]\.[0-9]/(deed\.[a-zA-Z_-]{2,32})?/#) != nil
        else { throw invalid }
        guard row["pageprops"] == nil || row["pageprops"]?.objectValue != nil else { throw invalid }
        let props = row["pageprops"]
        let disambiguation = props?["disambiguation"] != nil
        let qid = props?["wikibase_item"]?.stringValue ?? ""
        guard props?["wikibase_item"] == nil || qid.wholeMatch(of: /Q[1-9][0-9]{0,11}/) != nil else { throw invalid }
        let permalink = origin + "/w/index.php?oldid=\(rev)"
        let history = origin + "/w/index.php?curid=\(page.id)&action=history"
        let attribution = "Wikipedia contributors"
        let citation = "\(attribution). “\(page.title)” (\(language)), \(timestamp). \(permalink) · \(page.url) · \(history) · \(license) \(link)"
        let text = row["extract"]?.stringValue ?? ""
        let item: Fields = [
            "pageid":.string(page.id), "title":.string(page.title), "url":.string(page.url),
            "redirectedFrom":.string(original), "disambiguation":.bool(disambiguation),
            "qid":.string(disambiguation ? "" : qid), "revision":.string(String(rev)), "timestamp":.string(timestamp),
            "extract":.string(disambiguation ? "" : String(text.prefix(agent ? 512 : 4096))),
            "history":.string(history), "permalink":.string(permalink), "license":.string(license),
            "licenseURL":.string(link), "attribution":.string(attribution), "citation":.string(citation)
        ]
        return result(disambiguation ? "disambiguation" : "ok", rows: [.object(item)])
    }
}
