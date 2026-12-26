import Foundation

/// Credential shape shared by the account form and server. This table never
/// grants network permission. Each operation still needs a matching host route.
package struct ComponentServiceSource: Equatable, Sendable {
    package let id: String
    package let component: String
    package let origin: String
    package let method: String
    package let bound: Bool

    private init(_ id: String, _ component: String, _ host: String? = nil, method: String = "token") {
        self.id = id
        self.component = component
        self.origin = "https://" + (host ?? id + ".invalid")
        self.method = method
        self.bound = host == nil
    }

    private static let sources: [Self] = [
        .init("homeassistant", "home-assistant", method: "oauth"),
        .init("homehistory", "home-assistant"),
        .init("paperless", "paperless"),
        .init("immich", "photos"),
        .init("wordpress", "wordpress", method: "appPassword"),
        .init("zotero", "zotero", "api.zotero.org"),
        .init("readwise", "readwise", "readwise.io"),
        .init("reader", "readwise", "readwise.io"),
        .init("raindrop", "bookmarks", "api.raindrop.io"),
        .init("openalex", "research", "api.openalex.org"),
        .init("pubmed", "research", "eutils.ncbi.nlm.nih.gov"),
        .init("usda", "nutrition", "api.nal.usda.gov"),
        .init("aeroapi", "travel", "aeroapi.flightaware.com"),
        .init("tmdb", "movies", "api.themoviedb.org"),
        .init("toggl", "time-tracker", "api.track.toggl.com"),
        .init("googlebooks", "books", "books.googleapis.com"),
        .init("youtubepublic", "youtube", "youtube.googleapis.com"),
        .init("nextcloud", "webdav", method: "appPassword"),
        .init("caldav", "calendar", method: "appPassword"),
        .init("carddav", "contacts", method: "appPassword"),
        .init("mastodon", "mastodon", method: "oauth"),
        .init("shopify", "shopify", method: "oauth"),
        .init("trello", "project-management", "api.trello.com"),
        .init("stripe", "stripe", "api.stripe.com"),
        .init("sentry", "sentry", "sentry.io"),
        .init("discord", "bot-channels", "discord.com"),
        .init("telegram", "bot-channels", "api.telegram.org")
    ]

    package static func source(_ id: String) -> Self? {
        sources.first { $0.id == id }
    }

    /// WordPress.com REST needs a confidential exchange. The self-hosted
    /// application-password flow must never send a secret to these hosts.
    package static func isWordPressCom(_ host: String) -> Bool {
        let name = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return name == "wordpress.com" || name.hasSuffix(".wordpress.com")
    }

    package static func reserves(_ address: String?) -> Bool {
        guard let address, let host = URLComponents(string: address)?.host?.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return false }
        return isWordPressCom(host) || sources.contains { $0.origin == "https://" + host }
    }

    package var requiresNextcloudLogin: Bool { ["nextcloud","caldav","carddav"].contains(id) }
    package var isBot: Bool { id == "telegram" || id == "discord" }

    /// No account grouping based on this string. Most manual services do
    /// not expose stable identity evidence, so use a connection-local UUID.
    package func validSubject(_ subject: String) -> Bool {
        if requiresNextcloudLogin {
            // The verified OCS UID is an opaque path segment. Login name
            // and application password stay together in the host vault.
            return (1...255).contains(subject.utf8.count) && subject != "." && subject != ".." &&
                subject.rangeOfCharacter(from:.controlCharacters) == nil &&
                subject.trimmingCharacters(in:.whitespacesAndNewlines) == subject &&
                !subject.contains("/") && !subject.contains("\\")
        }
        if isBot { return subject.wholeMatch(of:/[1-9][0-9]{0,19}/) != nil && UInt64(subject) != nil }
        switch id {
        case "mastodon":
            return subject == "oauth" || subject.wholeMatch(of:/[a-z0-9.-]{3,253}:[1-9][0-9]{0,19}/) != nil
        case "stripe": return subject.wholeMatch(of:/acct_[A-Za-z0-9]{1,128}/) != nil
        case "trello": return subject.wholeMatch(of:/[a-f0-9]{24}/) != nil
        case "sentry": return subject.wholeMatch(of:/[1-9][0-9]{0,19}/) != nil
        case "zotero", "toggl":
            return subject.wholeMatch(of: /[1-9][0-9]{0,18}/) != nil && Int(subject) != nil
        case "wordpress":
            return subject.wholeMatch(of: /[a-zA-Z0-9_@. -]{1,60}/) != nil &&
                subject == subject.trimmingCharacters(in: .whitespaces)
        case "homeassistant":
            return !subject.isEmpty && subject.utf8.count <= 512
        default:
            return UUID(uuidString: subject) != nil
        }
    }

    func permitsSecret(_ value: String, subject: String) -> Bool {
        // Login Flow v2 credentials are never supplied by a manual form.
        guard !requiresNextcloudLogin, validSubject(subject), !value.isEmpty, value != subject else { return false }
        switch method {
        case "token":
            if id == "stripe" {
                // Only restricted sandbox keys. An account label or a test
                // resource selection cannot downgrade a live credential.
                return value.wholeMatch(of:/rk_test_[A-Za-z0-9_-]{1,512}/) != nil
            }
            if id == "trello" {
                return value.wholeMatch(of:/[A-Za-z0-9_-]{1,256}:[A-Za-z0-9_-]{1,2048}/) != nil
            }
            if id == "telegram" {
                guard value.hasPrefix(subject + ":"), value.utf8.count <= 1024,
                      value.dropFirst(subject.count + 1).wholeMatch(of:/[A-Za-z0-9_-]+/) != nil else { return false }
            }
            return value.utf8.count <= 8192 && value.utf8.allSatisfy { (33...126).contains($0) } &&
                (id != "toggl" || !value.contains(":"))
        case "appPassword":
            // WordPress displays application passwords in six groups of
            // four. Never accept an arbitrary site password in this field.
            return value.wholeMatch(of: /(?:[a-zA-Z0-9]{4} ){5}[a-zA-Z0-9]{4}|[a-zA-Z0-9]{24}/) != nil
        default: return false
        }
    }
}
