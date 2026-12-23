import AidesCore
import Foundation
import Network

/// A protocol profile, independent of package identity. Only the host can
/// resolve the destination, check its certificate and use the credential.
enum ComponentMailProfile: String, CaseIterable {
    case imap, smtp, icloud, icloudsmtp

    var sending: Bool { self == .smtp || self == .icloudsmtp }
    var preset: Bool { self == .icloud || self == .icloudsmtp }
    var origin: String {
        switch self {
        case .imap: "https://imap.invalid"
        case .smtp: "https://smtp.invalid"
        case .icloud: "https://imap.mail.me.com"
        case .icloudsmtp: "https://smtp.mail.me.com"
        }
    }

    static func account(_ row: ComponentJSON) -> Self? {
        guard let profile = Self(rawValue: row.text("declaration")),
              row.text("entry") == profile.rawValue, row.text("origin") == profile.origin,
              row.text("method") == "appPassword" else { return nil }
        return profile
    }

    var permissions: [String] {
        sending ? ["mail.send","mail.draft","mail.attachment"] :
            ["mail.list","mail.body","mail.attachment","mail.organize","mail.trash",
             "mail.draft","mail.sync","mail.agent","mail.local","mail.cloud"] + MailWidgetCounter.optionalScopes
    }

    func allows(_ scopes: [String]) -> Bool {
        !scopes.isEmpty && MailWidgetCounter.validSelection(scopes) && Set(scopes).isSubset(of: permissions) && (!sending || scopes.contains("mail.send"))
    }

    private static let apple = ["icloud.com","me.com","mac.com"]
    private static func restricted(_ name: String) -> Bool {
        (apple + ["gmail.com","googlemail.com","google.com","googleapis.com","googleusercontent.com"])
            .contains { name == $0 || name.hasSuffix("." + $0) }
    }

    func acceptsLogin(_ login: String) -> Bool {
        guard !login.isEmpty, login.utf8.count <= 512,
              login.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        if !login.contains("@") { return !sending }
        let parts = login.components(separatedBy:"@")
        guard parts.count == 2, login.utf8.count <= 254, parts[0].utf8.count <= 64,
              !parts[0].hasPrefix("."), !parts[0].hasSuffix("."), !parts[0].contains(".."),
              parts[0].wholeMatch(of: /[A-Za-z0-9.!#$%&'*+\-=?^_`{|}~]+/) != nil,
              Self.domain(parts[1]) else { return false }
        let domain = parts[1].lowercased()
        return preset ? Self.apple.contains(domain) : !Self.restricted(domain)
    }

    private static func domain(_ name: String) -> Bool {
        name.utf8.count <= 253 && name.contains(".") &&
        name.components(separatedBy:".").allSatisfy {
            $0.utf8.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-") &&
            $0.wholeMatch(of: /[A-Za-z0-9-]+/) != nil
        }
    }

    /// No URL field, userinfo, path or redirect. Presets have no editable
    /// network settings, including when rotating an existing credential.
    struct Server: Equatable {
        var host = ""
        var port = ""
        var startTLS = false
    }

    func endpoint(_ server: Server, privateNetwork: Bool) -> String? {
        if preset {
            guard server == Server(), !privateNetwork else { return nil }
            return sending ? "smtp+starttls://smtp.mail.me.com:587" : "imaps://imap.mail.me.com:993"
        }
        guard sending || !server.startTLS, let port = UInt16(server.port),
              port > 0, String(port) == server.port else { return nil }
        var host = server.host.trimmed.lowercased()
        guard !host.contains("%"), !Self.restricted(host) else { return nil }
        if IPv6Address(host) != nil { host = "[" + host + "]" }
        else if IPv4Address(host) == nil {
            guard Self.domain(host), !host.hasSuffix(".localhost"),
                  host.split(separator: ".").last?.contains(where: \.isLetter) == true else { return nil }
        }
        let scheme = sending ? (server.startTLS ? "smtp+starttls" : "smtps") : "imaps"
        return "\(scheme)://\(host):\(port)"
    }
}
