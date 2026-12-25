import Foundation

/// The native form and the host must agree on the boundaries of each
/// manual connection. The host also checks the peer and TLS at dispatch.
package enum ManualConnectionPolicy {
    package static let iCloudDomains = ["icloud.com", "me.com", "mac.com"]
    private static let reserved = iCloudDomains + [
        "gmail.com", "googlemail.com", "google.com", "googleapis.com", "googleusercontent.com",
        "outlook.com", "office365.com", "hotmail.com", "live.com", "msn.com", "onmicrosoft.com",
        "fastmail.com", "fastmail.fm", "messagingengine.com"
    ]

    /// Apply to both the mail server and the domain of a full login.
    /// A matching word in an unrelated hostname has no significance.
    package static func reservedForMail(_ name: String) -> Bool {
        let domain = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return reserved.contains { domain == $0 || domain.hasSuffix("." + $0) }
    }

    package static let incoming = [
        "mail.list", "mail.body", "mail.attachment", "mail.organize", "mail.trash",
        "mail.draft", "mail.sync", "mail.agent", "mail.local", "mail.cloud"
    ]
    package static let counters = ["mail.important", "mail.pending", "mail.today"]
    package static let outgoing = ["mail.send", "mail.draft", "mail.attachment"]
    package static let webDAV = [
        "dav.list", "dav.read", "dav.create", "dav.replace", "dav.move", "dav.sync",
        "dav.agent", "dav.local", "dav.cloud"
    ]

    package static func permitsMail(_ scopes: Set<String>, sending: Bool) -> Bool {
        if sending { return scopes.contains("mail.send") && scopes.isSubset(of: outgoing) }
        return !scopes.isEmpty && scopes.isSubset(of: incoming + counters) &&
            (scopes.isDisjoint(with: counters) || scopes.isSuperset(of: ["mail.list", "mail.sync"]))
    }

    package static func permitsWebDAV(_ scopes: Set<String>) -> Bool {
        scopes.contains("dav.list") && scopes.isSubset(of: webDAV) &&
            (!scopes.contains("dav.replace") || scopes.contains("dav.read")) &&
            (scopes.isDisjoint(with: ["dav.local", "dav.cloud"]) || scopes.contains("dav.agent"))
    }

    /// Validate without trimming or changing the credential. The limits
    /// reflect the protocol encoders, including SMTP AUTH PLAIN framing.
    package static func validSecret(_ value: String, declaration: String, subject: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 32768,
              value.trimmingCharacters(in: .whitespacesAndNewlines) == value,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              !value.contains(where: \.isNewline) else { return false }
        switch declaration {
        case "notion": return value.utf8.allSatisfy { (33...126).contains($0) }
        case "icloud", "imap": return value.utf8.count <= 1024
        case "icloudsmtp", "smtp": return value.utf8.count + subject.utf8.count + 2 <= 9216
        default: return true
        }
    }
}
