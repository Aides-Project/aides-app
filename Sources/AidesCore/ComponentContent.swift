import Foundation

/// A display-only destination, never a URL for host retrieval. Parse the
/// authority independently of URL's repairs. Keep the ASCII name (including
/// any punycode) visible in the confirmation and hand off that exact URL.
package struct ComponentDestination: Equatable, Sendable {
    package let domain: String
    package let url: URL

    package init?(_ raw: String) {
        guard raw.utf8.count <= 2048, raw.prefix(8).lowercased() == "https://",
              raw.utf8.allSatisfy({ (33...126).contains($0) && $0 != 92 }),
              let decoded = raw.removingPercentEncoding,
              !decoded.contains("%"), !decoded.contains("\\"),
              ComponentContentText.safe(decoded, multiline: false) else { return nil }
        let authority = raw.dropFirst(8).prefix { !"/?#".contains($0) }.lowercased()
        let host = authority.hasSuffix(":443") ? String(authority.dropLast(4)) : authority
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.utf8.count <= 253, labels.count >= 2, labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
        }), let suffix = labels.last, suffix.count >= 2, suffix.allSatisfy(\.isLetter),
              !["local","localhost","internal","lan","home","arpa","onion"].contains(suffix),
              let url = URL(string: raw, encodingInvalidCharacters: false),
              url.absoluteString == raw, url.host()?.lowercased() == host,
              url.user == nil, url.password == nil else { return nil }
        self.url = url
        domain = host
    }
}

package enum ComponentContentText {
    package static func safe(_ value: String, multiline: Bool = true) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            if multiline && [9,10,13].contains(scalar.value) { return true }
            if [0x200c,0x200d].contains(scalar.value) { return true }
            return !scalar.properties.isBidiControl && !CharacterSet.controlCharacters.contains(scalar)
                && scalar.value != 0xfffd && (multiline || !CharacterSet.newlines.contains(scalar))
        }
    }
}
