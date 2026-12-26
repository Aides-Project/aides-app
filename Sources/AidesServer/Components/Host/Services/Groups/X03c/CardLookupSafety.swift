import Foundation

/// The server can place a phone number, link or mailbox inside FN or ORG.
/// Keep an ambiguous query or page on the native path. Dropping individual
/// rows would make an ambiguous name look unique and break pagination.
enum CardLookupSafety {
    /// The model path below remains stricter even with both native grants.
    /// Recognize dial strings across punctuation, full-width digits and spaces
    /// without treating a domain or a short company number as a contact method.
    static func mayDisplay(_ value: String, scopes: Set<String>) -> Bool {
        let email = scopes.contains("card.email")
        let phone = scopes.contains("card.phone")
        if value.isEmpty || (email && phone) { return true }
        let text = value.precomposedStringWithCompatibilityMapping.lowercased()
        if !email && (text.unicodeScalars.contains("@") || text.contains("mailto:")) { return false }
        if phone { return true }
        if text.contains("tel:") || text.contains("sms:") { return false }
        // A granted mailbox can have an entirely numeric local part.
        let remainder = email && text.contains("@")
            ? text.replacing(/[a-z0-9._+%-]{1,64}@[a-z0-9-]+(?:\.[a-z0-9-]+)+/, with:"x")
            : text
        var digits = 0
        for scalar in remainder.unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) {
                digits += 1
                if digits >= 6 { return false }
            } else if CharacterSet.letters.contains(scalar) {
                digits = 0
            }
        }
        return true
    }

    static func allows(_ value: String) -> Bool {
        if value.isEmpty { return true }
        let folded = value.precomposedStringWithCompatibilityMapping.lowercased()
        let scalars = folded.unicodeScalars
        guard scalars.contains(where: CharacterSet.letters.contains),
              !scalars.contains(where: { $0.properties.isDefaultIgnorableCodePoint || $0.properties.isBidiControl }),
              scalars.filter(CharacterSet.decimalDigits.contains).count < 6,
              !folded.contains("@"), !folded.contains("://"),
              !folded.contains("mailto:"), !folded.contains("tel:"), !folded.contains("www."),
              folded.firstMatch(of: /[\p{L}\p{N}]\.[\p{L}]{2,}/) == nil,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue |
                                                          NSTextCheckingResult.CheckingType.phoneNumber.rawValue)
        else { return false }
        return detector.firstMatch(in:value,range:NSRange(value.startIndex...,in:value)) == nil
    }
}
