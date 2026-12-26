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
        if let source = ComponentServiceSource.source(declaration) {
            return source.permitsSecret(value, subject: subject)
        }
        switch declaration {
        case "notion": return value.utf8.allSatisfy { (33...126).contains($0) }
        case "icloud", "imap": return value.utf8.count <= 1024
        case "icloudsmtp", "smtp": return value.utf8.count + subject.utf8.count + 2 <= 9216
        default: return true
        }
    }
}

/// Shared by native form validation and host transport. Even an allowed
/// literal still needs the host's local-interface and peer checks.
package enum ServiceAddressPolicy {
    /// The address is in host byte order, with the first octet in the high byte.
    package static func permitsIPv4(_ n: UInt32, privateNetwork: Bool) -> Bool {
        func within(_ network: UInt32, _ bits: Int) -> Bool { (n ^ network) >> (32 - bits) == 0 }
        if privateNetwork {
            return within(0x0a000000, 8) || within(0xac100000, 12) || within(0xc0a80000, 16)
        }
        // Exclude special-use ranges and the Azure platform virtual address.
        return !(within(0, 8) || within(0x0a000000, 8) || within(0x64400000, 10) ||
                 within(0x7f000000, 8) || n == 0xa83f8110 || within(0xa9fe0000, 16) ||
                 within(0xac100000, 12) || within(0xc0000000, 24) || within(0xc0000200, 24) ||
                 within(0xc0586300, 24) || within(0xc0a80000, 16) || within(0xc6120000, 15) ||
                 within(0xc6336400, 24) || within(0xcb007100, 24) || n >= 0xe0000000)
    }

    package static func permitsIPv6(_ bytes: [UInt8], privateNetwork: Bool) -> Bool {
        guard bytes.count == 16 else { return false }
        if privateNetwork {
            // Exclude the metadata address fd00:ec2::254.
            let metadata: [UInt8] = [0xfd, 0x00, 0x0e, 0xc2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0x54]
            return bytes[0] & 0xfe == 0xfc && bytes != metadata
        }
        guard bytes[0] & 0xe0 == 0x20 else { return false }
        return !((bytes.starts(with: [0x20, 1]) && bytes[2] < 2) ||
                 bytes.starts(with: [0x20, 1, 0x0d, 0xb8]) || bytes.starts(with: [0x20, 2]) ||
                 (bytes[0] == 0x3f && bytes[1] & 0xf0 == 0xf0))
    }
}
