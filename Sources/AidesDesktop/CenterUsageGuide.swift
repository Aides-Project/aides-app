import Foundation

/// Presentation text can describe a release. It must never decide whether a
/// service, account or operation is available. Keep every caveat in its context.
struct CenterUsageGuide {
    let summary: String
    let sections: [String]

    init(summary: String, usage: String) {
        let trim = CharacterSet.whitespacesAndNewlines
        self.summary = summary.trimmingCharacters(in: trim)
        let text = usage.trimmingCharacters(in: trim)
        guard !text.isEmpty, text != self.summary else {
            sections = []
            return
        }
        // v1 delivers plain text. Follow its paragraph boundaries, not keywords
        // or guessed headings. Bound extra spacing without dropping the tail.
        var parts = text.split(maxSplits: 63, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: trim) }.filter { !$0.isEmpty }
        if parts.first == self.summary { parts.removeFirst() }
        sections = parts
    }
}
