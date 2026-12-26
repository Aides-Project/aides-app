import AidesCore
import Foundation

extension SearchConsoleAPI {
    /// The returned URL is display text only. Retain the selected property's
    /// boundary, strip queries/fragments and never follow provider links.
    private func landing(_ value: String, in site: String) throws -> String {
        guard value.utf8.count <= 8192, !value.contains("\\"),
              var parts = URLComponents(string: value, encodingInvalidCharacters: false),
              let scheme = parts.scheme, ["https", "http"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.percentEncodedHost?.lowercased() == host,
              !parts.path.contains("\\"), !parts.path.contains("%"),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              parts.path.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw ComponentAdapterError.invalid }
        parts.query = nil
        parts.fragment = nil
        guard let clean = parts.string, clean.utf8.count <= 1536 else { throw ComponentAdapterError.limit }
        if site.hasPrefix("sc-domain:") {
            let domain = String(site.dropFirst("sc-domain:".count)).lowercased()
            guard host == domain || host.hasSuffix("." + domain) else { throw ComponentAdapterError.denied }
        } else {
            guard let prefix = URLComponents(string: site), prefix.host?.lowercased() == host, prefix.scheme == scheme,
                  parts.percentEncodedPath.hasPrefix(prefix.percentEncodedPath)
            else { throw ComponentAdapterError.denied }
        }
        return clean
    }

    func details(_ site: String, _ window: SearchConsoleWindow) async throws -> [String:CJ] {
        guard scope.caller == "view", scope.operation == "details" else { throw ComponentAdapterError.denied }
        let size = 10, start = (scope.page - 1) * size
        var pages = try ServiceOffsetWindow(limit: size, maxPages: 2)
        var seen = Set<[String]>()
        func project(_ rows: [CJ]) throws -> [CJ] {
            try rows.map { row in
                guard let values = row["keys"]?.arrayValue, values.count == 3,
                      let date = values[0].stringValue, let keyword = values[1].stringValue,
                      let url = values[2].stringValue, !keyword.isEmpty, keyword.utf8.count <= 512,
                      keyword.rangeOfCharacter(from: .controlCharacters) == nil,
                      scope.keyword == nil || scope.keyword?.utf8.elementsEqual(keyword.utf8) == true,
                      (window.previousStart...window.currentEnd).contains(date),
                      seen.insert([date, keyword, url]).inserted else { throw ComponentAdapterError.invalid }
                _ = try SearchConsoleWindow.parse(date)
                let metrics = try SearchConsoleMetrics(row)
                var item: [String:CJ] = [
                    "date": .string(date), "keyword": .string(keyword),
                    "landingPage": .string(try landing(url, in: site)),
                    "clicks": .int(metrics.clicks), "impressions": .int(metrics.impressions), "ctr": .number(metrics.ctr)
                ]
                if let rank = metrics.position { item["position"] = .number(rank) }
                return .object(item)
            }
        }
        let items = try await project(rows(site, from: window.previousStart, through: window.currentEnd,
                                           kind: .details, offset: start, limit: size))
        guard start == 0 || !items.isEmpty else { throw ComponentAdapterError.conflict }
        var fields: [String:CJ] = ["page": .int(scope.page), "items": .array(items), "topRowsOnly": .bool(true)]
        if let keyword = scope.keyword { fields["keyword"] = .string(keyword) }
        // A full page does not prove a further page exists. Validate one row
        // at the next startRow before exposing the native continuation.
        if try pages.advance(count: items.count), scope.page < 100 {
            let probe = try await project(rows(site, from: window.previousStart, through: window.currentEnd,
                                               kind: .details, offset: start + pages.offset, limit: 1))
            if !probe.isEmpty { fields["next"] = .int(scope.page + 1) }
        }
        return fields
    }
}
