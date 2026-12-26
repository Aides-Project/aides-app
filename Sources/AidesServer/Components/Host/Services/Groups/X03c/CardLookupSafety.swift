import Foundation

/// The server can place a phone number, link or mailbox inside FN or ORG.
/// Keep an ambiguous query or page on the native path. Dropping individual
/// rows would make an ambiguous name look unique and break pagination.
enum CardLookupSafety {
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
