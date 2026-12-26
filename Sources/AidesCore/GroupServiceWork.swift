import Foundation

extension GroupServiceLinks {
    static let workReads: [String: (slot: String, operations: Set<String>)] = [
        "asana": ("project", ["tasks", "detail", "subtasks"]),
        "trello": ("board", ["cards", "detail", "comments"]),
        "jira": ("project", ["issues", "detail"]),
        "confluence": ("resource", ["tree", "search", "recent", "detail", "diff"]),
        "miro": ("board", ["board"]),
        "feishu": ("folder", ["search", "blocks", "records"]),
        "lark": ("folder", ["search", "blocks", "records"]),
        "blogger": ("blog", ["posts", "detail"]),
        "mastodon": ("resource", ["home", "bookmarks", "detail"])
    ]

    func matchesWork(_ subject: String, _ endpoint: String?, _ resource: String) -> Bool {
        guard endpoint == nil || profile == "mastodon" else { return false }
        switch profile {
        case "asana": return subject.wholeMatch(of: /[1-9][0-9]{0,23}/) != nil
        case "trello": return subject.wholeMatch(of: /[a-f0-9]{24}/) != nil
        case "jira", "confluence": return subject.wholeMatch(of: /[A-Za-z0-9:_-]{1,128}/) != nil
        case "miro", "feishu", "lark":
            let parts = resource.components(separatedBy: ".")
            guard parts.count == 3, subject.hasPrefix(parts[1] + ":") else { return false }
            if profile == "miro" { return subject.wholeMatch(of: /[1-9][0-9]{0,23}:[1-9][0-9]{0,23}/) != nil }
            return subject.wholeMatch(of: /[A-Za-z0-9_-]{1,128}:ou_[A-Za-z0-9_-]{1,128}/) != nil
        case "blogger": return subject != "oauth" && subject.wholeMatch(of: /[A-Za-z0-9_-]{1,255}/) != nil
        case "mastodon":
            let pair = subject.components(separatedBy: ":")
            return pair.count == 2 && endpoint == "https://" + pair[0] &&
                resource == "mastodon." + pair[0] + "." + pair[1]
        default: return false
        }
    }

    static func work(_ profile: String, _ operation: String, _ result: Value, _ resource: String) -> [Row]? {
        guard let status = result["status"]?.stringValue, ["ok", "partial", "empty"].contains(status),
              let items = result["items"]?.arrayValue, !items.isEmpty || status == "empty" else { return nil }
        var rows = [Row]()
        if profile == "miro" {
            guard let match = resource.wholeMatch(of: /miro\.([1-9][0-9]{0,23})\.([A-Za-z0-9_-]{1,64}={0,2})/),
                  result["team"] == .string(String(match.1)), result["board"] == .string(String(match.2))
            else { return nil }
            let url = "https://miro.com/app/board/" + match.2 + "/"
            guard let root = Row(0, result, ["link": url]) else { return nil }
            rows.append(root)
            for (index, item) in items.prefix(63).enumerated() {
                guard let key = item["id"]?.stringValue, key.wholeMatch(of: /[1-9][0-9]{0,23}/) != nil,
                      let row = Row(index, item, ["link": url + "?moveToWidget=" + key]) else { return nil }
                rows.append(row)
            }
            return rows
        }
        guard items.count <= 64, status != "empty" else { return nil }
        for (index, item) in items.enumerated() {
            guard let id = item["id"]?.stringValue, let link = item["link"]?.stringValue,
                  let target = ComponentDestination(link) else { continue }
            let valid: Bool
            switch profile {
            case "asana":
                guard let scope = resource.wholeMatch(of: /asana\.[1-9][0-9]{0,23}\.([1-9][0-9]{0,23})/),
                      id.wholeMatch(of: /[1-9][0-9]{0,23}/) != nil else { return nil }
                valid = link == "https://app.asana.com/0/" + scope.1 + "/" + id
            case "trello":
                guard resource.wholeMatch(of: /trello\.[0-9a-f]{24}\.[0-9a-f]{24}/) != nil,
                      id.wholeMatch(of: /[0-9a-f]{24}/) != nil,
                      let path = link.wholeMatch(of: #/https://trello\.com/c/[A-Za-z0-9]{8}(?:\#comment-([0-9a-f]{24}))?/#)
                else { return nil }
                valid = operation == "comments" ? path.1.map(String.init) == id : path.1 == nil
            case "jira", "confluence":
                valid = atlassian(profile, resource, result, item, id, link)
            case "feishu", "lark":
                valid = lark(profile, operation, resource, result, item, id, target)
            case "blogger":
                // Third-party domains remain text. Only directly hosted
                // published posts have a bounded, recognisable destination.
                valid = result["source"] == .string("blogger") && result["domain"] == .string(target.domain) &&
                    item["state"] == .string("LIVE") && resource.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil &&
                    id.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil &&
                    link.wholeMatch(of: #/https://[a-z0-9-]{1,63}\.blogspot\.com/[0-9]{4}/[0-9]{2}/[A-Za-z0-9_-]+\.html/#) != nil
            case "mastodon":
                // Never open a federated origin just because it appeared
                // in the feed. The current instance must own the link.
                guard result["instance"] == .string(target.domain), let owner = result["account"]?.stringValue,
                      let actor = item["author"]?.stringValue, actor.wholeMatch(of: /@[A-Za-z0-9_.-]{1,64}/) != nil,
                      let suffix = resource.split(separator: ".").last, suffix.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil,
                      id.wholeMatch(of: /[1-9][0-9]{0,19}/) != nil else { continue }
                valid = resource == "mastodon." + target.domain + "." + suffix &&
                    owner == target.domain + ":" + suffix && link == "https://" + target.domain + "/" + actor + "/" + id
            default: return nil
            }
            if valid, let row = Row(index, item, ["link": link]) { rows.append(row) }
        }
        return rows
    }

    private static func atlassian(_ profile: String, _ resource: String, _ result: Value,
                                  _ item: Value, _ id: String, _ link: String) -> Bool {
        let parts = resource.components(separatedBy: ".")
        guard parts.count == (profile == "jira" ? 3 : 4), parts[0] == profile,
              UUID(uuidString: parts[1])?.uuidString.lowercased() == parts[1],
              (Array(parts.dropFirst(2)) + [id]).allSatisfy({ $0.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil }),
              let site = result["site"]?.stringValue,
              site.wholeMatch(of: #/https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.atlassian\.net/#) != nil
        else { return false }
        if profile == "jira" {
            guard let key = item["key"]?.stringValue, key.wholeMatch(of: /[A-Z][A-Z0-9_]{0,63}-[1-9][0-9]{0,18}/) != nil
            else { return false }
            return link == site + "/browse/" + key
        }
        guard result["root"] == .string(parts[3]) else { return false }
        let page = site + "/wiki/pages/viewpage.action?pageId=" + id
        if item["state"] == .string("current") { return link == page }
        guard item["state"] == .string("historical"), let version = item["version"]?.stringValue,
              version.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil else { return false }
        return link == page + "&pageVersion=" + version
    }

    private static func lark(_ profile: String, _ operation: String, _ resource: String, _ result: Value,
                             _ item: Value, _ id: String, _ target: ComponentDestination) -> Bool {
        let parts = resource.components(separatedBy: ".")
        let domain = profile == "feishu" ? "feishu.cn" : "larksuite.com"
        guard parts.count == 3, parts[0] == profile, result["source"] == .string(profile),
              [parts[1], parts[2], id].allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil }),
              target.domain == domain || (target.domain.hasSuffix("." + domain) &&
                target.domain.dropLast(domain.count + 1).wholeMatch(of: /[a-z0-9][a-z0-9-]{0,62}/) != nil)
        else { return false }
        let root = "https://" + target.domain
        let raw = target.url.absoluteString
        guard raw.hasPrefix(root) else { return false }
        let path = raw.dropFirst(root.count)
        switch operation {
        case "search":
            return (item["type"] == .string("docx") && path == "/docx/" + id) ||
                (item["type"] == .string("bitable") && path == "/base/" + id)
        case "blocks":
            return path.wholeMatch(of: #//docx/[A-Za-z0-9_-]{1,128}\#[A-Za-z0-9_-]{1,128}/#) != nil &&
                path.hasSuffix("#" + id)
        case "records":
            return path.wholeMatch(of: #//base/[A-Za-z0-9_-]{1,128}\?table=[A-Za-z0-9_-]{1,128}&view=[A-Za-z0-9_-]{1,128}&record=[A-Za-z0-9_-]{1,128}/#) != nil &&
                path.hasSuffix("&record=" + id)
        default: return false
        }
    }
}
