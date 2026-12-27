import AidesCore
import Foundation

struct MastodonStatus: Sendable {
    let id, author, link, warning, body, visibility, language, updated, version, contentVersion: String
    let sensitive, bookmarked: Bool
    var visibleBody: String { sensitive || !warning.isEmpty ? "" : body }

    static func permitted(_ row: CJ) -> Bool {
        guard row["deleted"] != .bool(true), row["deleted_at"] == nil || row["deleted_at"] == .null,
              row["account"]?["suspended"] != .bool(true) else { return false }
        // Do not reveal keyword hits, including via search, reblogs or details.
        return row["filtered"] == nil || row["filtered"] == .null || row["filtered"] == .array([])
    }

    init?(_ original: CJ, access: MastodonAccess) throws {
        guard Self.permitted(original) else { return nil }
        let row: CJ
        if let boosted = original["reblog"], boosted != .null {
            guard boosted.objectValue != nil, Self.permitted(boosted),
                  boosted["reblog"] == nil || boosted["reblog"] == .null else { return nil }
            row = boosted
        } else {
            row = original
        }
        let id = try row.field("id")
        let visibility = try row.field("visibility")
        guard MastodonAccess.numeric(id), let account = row["account"],
              let accountID = account["id"]?.stringValue, MastodonAccess.numeric(accountID),
              let sensitive = row["sensitive"]?.boolValue, let bookmarked = row["bookmarked"]?.boolValue,
              let outerSensitive = original["sensitive"]?.boolValue, let outerWarning = original["spoiler_text"]?.stringValue,
              let html = row["content"]?.stringValue, let innerWarning = row["spoiler_text"]?.stringValue,
              ["public", "unlisted", "private", "direct"].contains(visibility)
        else { throw ComponentAdapterError.invalid }
        let acct = try MastodonAccess.checked(account.field("acct"), bytes: 320)
        let parts = acct.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts[0].wholeMatch(of: /[A-Za-z0-9_.-]{1,64}/) != nil else {
            throw ComponentAdapterError.invalid
        }
        let host = parts.count == 1 ? access.site.endpoint.host : String(parts[1]).lowercased()
        let source = try ServiceInstance(bound: "https://" + host, privateNetwork: false)
        guard source.endpoint.authority == source.endpoint.host, host == source.endpoint.host,
              host.split(separator: ".").last?.contains(where: \.isLetter) == true else {
            throw ComponentAdapterError.invalid
        }
        let local = "https://" + access.site.endpoint.host + "/@\(acct)/\(id)"
        // A remote status id is not necessarily the id used by its origin.
        // Preserve canonical HTTPS links on the author's site, otherwise use
        // the local permalink. No link, card, attachment or avatar is fetched.
        if let href = row["url"]?.stringValue, href.utf8.count <= 2048,
           href.hasPrefix("https://" + host + "/"), let url = try? source.resolve(href),
           url.path.wholeMatch(of: #//@[A-Za-z0-9_.-]+/[0-9]+/#) != nil,
           url.path.split(separator: "/").first == "@" + parts[0],
           parts.count == 2 || href == local {
            link = href
        } else { link = local }
        self.id = id
        self.visibility = visibility
        // A boost may carry restrictions not present on the original. Apply
        // both layers before filtering or exposing a list projection.
        self.sensitive = outerSensitive || sensitive
        self.bookmarked = bookmarked
        author = "@" + acct
        let warnings = outerWarning == innerWarning ? [innerWarning] : [outerWarning, innerWarning]
        warning = try MastodonAccess.checked(warnings.filter { !$0.isEmpty }.joined(separator: "\n"), bytes: 4096)
        body = try MastodonAccess.checked(ZoteroLibrary.plain(html), bytes: 16384)
        language = try MastodonAccess.checked(row["language"]?.text ?? "", bytes: 32)
        updated = try MastodonAccess.checked(row["edited_at"]?.stringValue ?? row.field("created_at"), bytes: 64)
        guard ISO8601DateFormatter().date(from: updated) != nil ||
              (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(updated)) != nil else {
            throw ComponentAdapterError.invalid
        }
        contentVersion = try TaskBasis.fingerprint([access.identity, id, accountID, acct, visibility, language,
            updated, warning, html, String(self.sensitive), link])
        version = try TaskBasis.fingerprint([contentVersion, String(bookmarked)])
    }

    func item(reveal: Bool = false) -> CJ {
        .object(["id": .string(id), "title": .string(ServiceRowText.details([author, updated])),
                 "author": .string(author), "link": .string(link), "visibility": .string(visibility),
                 "language": .string(language), "warning": .string(warning),
                 "body": .string(reveal ? body : visibleBody), "updated": .string(updated),
                 "sensitive": .bool(sensitive), "bookmarked": .bool(bookmarked), "version": .string(version)])
    }
}
