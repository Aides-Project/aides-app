import Foundation

extension GroupServiceLinks {
    private static let languages = ["en", "zh", "fr", "de", "ja", "es", "it", "pt", "ko", "ru"]

    static func knowledge(_ profile: String, _ operation: String, _ result: Value) -> [Row]? {
        if profile == "anilist" {
            guard ["searchanime", "animedetails"].contains(operation),
                  let summary = result["summary"]?.arrayValue, summary.count == 1,
                  summary[0]["source"] == .string("AniList"), let status = summary[0]["status"]?.stringValue,
                  ["ok", "limit"].contains(status), let titles = result["titles"]?.arrayValue,
                  titles.count <= (operation == "searchanime" ? 10 : 1) else { return nil }
            return titles.enumerated().compactMap { index, item in
                guard let id = item["animeId"]?.stringValue, let n = Int32(id), n > 0, String(n) == id else { return nil }
                return Row(index, item, ["url": "https://anilist.co/anime/" + id])
            }
        }
        guard let status = result["status"]?.stringValue,
              status == "ok" || (profile == "wikidata" && status == "partial") ||
                (operation == "article" && status == "disambiguation"),
              result["source"] == .string(profile), let language = result["language"]?.stringValue,
              languages.contains(language), let records = result["items"]?.arrayValue,
              records.count <= (["search", "searchentities"].contains(operation) ? 10 : 1) else { return nil }
        var links = [Row]()
        for (index, item) in records.enumerated() {
            var expected = [String: String]()
            switch (profile, operation) {
            case ("wikipedia", "search"), ("wikipedia", "article"):
                guard let page = item["pageid"]?.stringValue, page.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil
                else { return nil }
                let origin = "https://" + language + ".wikipedia.org"
                expected["url"] = origin + "/?curid=" + page
                if operation == "article" {
                    guard let revision = version(item), let license = item["licenseURL"]?.stringValue,
                          license.wholeMatch(of: #/https://creativecommons\.org/licenses/by-sa/[0-9]\.[0-9]/(deed\.[a-zA-Z_-]{2,32})?/#) != nil
                    else { return nil }
                    expected["history"] = origin + "/w/index.php?curid=" + page + "&action=history"
                    expected["permalink"] = origin + "/w/index.php?oldid=" + revision
                    expected["licenseURL"] = license
                }
            case ("wikidata", "searchentities"), ("wikidata", "getentity"):
                guard let qid = item["qid"]?.stringValue, qid.wholeMatch(of: /Q[1-9][0-9]{0,11}/) != nil
                else { return nil }
                expected["url"] = "https://www.wikidata.org/wiki/" + qid
                if operation == "getentity" {
                    guard let revision = version(item) else { return nil }
                    expected["permalink"] = "https://www.wikidata.org/w/index.php?title=" + qid + "&oldid=" + revision
                    expected["licenseURL"] = "https://creativecommons.org/publicdomain/zero/1.0/"
                }
            case ("met", "object"):
                guard let id = item["objectID"]?.stringValue, id.wholeMatch(of: /[1-9][0-9]{0,9}/) != nil
                else { return nil }
                expected["objectURL"] = "https://www.metmuseum.org/art/collection/search/" + id
            default: return nil
            }
            guard let row = Row(index, item, expected) else { return nil }
            links.append(row)
        }
        if profile == "wikidata", operation == "getentity", !links.isEmpty,
           let labels = result["labels"]?.arrayValue, labels.count <= languages.count {
            // An unrepresentable translated title does not invalidate the
            // entity or its other translations.
            for (index, item) in labels.enumerated() {
                guard let code = item["language"]?.stringValue, languages.contains(code),
                      let article = item["article"]?.stringValue, !article.isEmpty, article.utf8.count <= 1024,
                      var target = URLComponents(string: "https://" + code + ".wikipedia.org/w/index.php") else { continue }
                target.queryItems = [URLQueryItem(name: "title", value: article)]
                guard let raw = target.string?.replacingOccurrences(of: "+", with: "%2B"),
                      let row = Row(index, item, ["url": raw]) else { continue }
                links.append(row)
            }
        }
        return links
    }

    private static func version(_ item: Value) -> String? {
        guard let revision = item["revision"]?.stringValue,
              let n = Int(revision), n > 0, String(n) == revision else { return nil }
        return revision
    }
}
