import Foundation

/// Only an explicit I-number at the start of a line declares a source.
/// The declaration chooses a review form. It grants no access.
package enum ComparisonLayout {
    package static func permitsWholeReview(_ text: String) -> Bool {
        let layout = sections(text)
        return !layout.parts.isEmpty && layout.evidence.isEmpty
    }

    /// A malformed declaration cannot fall back to full-message sharing.
    /// Ordinary lists, headings and revisions have no special meaning here.
    package static func sections(_ text: String) -> (parts: [String], evidence: Range<Int>) {
        let invalid = ([String](), 0..<0)
        guard text.utf8.count <= 32_768, !text.utf8.contains(0),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return invalid }

        var markers = [Range<String.Index>]()
        for line in text.split(whereSeparator: \.isNewline) {
            let label = line.drop(while: \.isWhitespace)
            guard label.first == "I" else { continue }
            let number = label.dropFirst().prefix { $0.isASCII && $0.isNumber }
            let separator = label[number.endIndex...].drop(while: \.isWhitespace)
            guard !number.isEmpty, separator.first == ":" || separator.first == "：" else { continue }
            guard markers.count < 2, number == String(markers.count + 1) else { return invalid }
            markers.append(label.startIndex..<text.index(after: separator.startIndex))
        }
        if markers.isEmpty { return ([text], 0..<0) }
        guard markers.count == 2 else { return invalid }

        // Keep headings and all continuation lines with their original.
        // Only the prefix can supply unassigned supplemental conditions.
        func part(_ range: Range<String.Index>) -> String {
            text[range].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let first = markers[0], second = markers[1]
        guard !part(first.upperBound..<second.lowerBound).isEmpty,
              !part(second.upperBound..<text.endIndex).isEmpty else { return invalid }
        let lead = part(text.startIndex..<first.lowerBound)
        let originals = [part(first.lowerBound..<second.lowerBound), part(second.lowerBound..<text.endIndex)]
        return lead.isEmpty ? (originals, 0..<2) : ([lead] + originals, 1..<3)
    }
}
