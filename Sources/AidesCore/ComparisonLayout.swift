import Foundation

/// A heading declares a position in the editor. It never grants access.
package enum ComparisonLayout {
    /// No markers is the only case eligible for a *separate* whole-message
    /// review. An invalid or incomplete pair cannot fall back to this path.
    package static func permitsWholeReview(_ text: String) -> Bool {
        let layout = sections(text)
        return !layout.parts.isEmpty && layout.evidence.isEmpty
    }

    // A label starts a line and needs a delimiter, except for a standalone
    // I-number. No punctuation inside a sentence starts a new source.
    private static let markers: NSRegularExpression? = {
        let line = #"(?m)^[ \t]*(?:(?:[-*•]|#{1,6})[ \t]+)?"#
        let stem = #"(?:I(?=[0-9])|\p{Han}{1,24}|[\p{L}_-]{1,24}[ \t]+)?"#
        let index = #"(?:[A-Z甲乙丙丁一二三四五六七八九十]|[0-9]{1,2})"#
        let tag = "(?:" + stem + index + #"|[甲乙丙丁一二三四](?:方|组|号|队))"#
        let end = #"[ \t]*(?:[:：=、]|[.)](?=[ \t]))"#
        let revision = #"(?i:(?:rev(?:ision)?\.?|version|v|修订版?|版本)[ \t]*#?[0-9]{1,4})"#
        let brackets = #"(?:【"# + tag + #"】|\["# + tag + #"\](?!\()|（"# + tag + #"）|\("# + tag + #"\))"#
        let heading = "(" + revision + #")[ \t]*[,，:：]|("# + tag + ")" + end
            + "|(" + brackets + #")[ \t]*[:：]?|(I[0-9]{1,2})[ \t]*$|([①②③④⑤⑥⑦⑧⑨⑩])"#
        return try? NSRegularExpression(pattern: line + "(?:" + heading + ")")
    }()

    private static func paired(_ first: NSTextCheckingResult, _ second: NSTextCheckingResult, in value: NSString) -> Bool {
        if first.range(at: 1).location != NSNotFound || second.range(at: 1).location != NSNotFound {
            // A revision label names a version, not its ordinal in the pair.
            let a = first.range(at: 1), b = second.range(at: 1)
            return a.location != NSNotFound && b.location != NSNotFound &&
                value.substring(with: a).lowercased() != value.substring(with: b).lowercased()
        }
        func tag(_ match: NSTextCheckingResult) -> String {
            for index in 2..<match.numberOfRanges {
                let range = match.range(at: index)
                guard range.location != NSNotFound else { continue }
                let raw = value.substring(with: range)
                return index == 3 ? String(raw.dropFirst().dropLast()) : raw
            }
            return ""
        }
        let a = tag(first), b = tag(second)
        let leading = a.contains(/^[甲一][方组号队]$/)
        guard let ordinal = leading ? a.first : a.last,
              let next = ["A": "B", "1": "2", "甲": "乙", "一": "二", "①": "②"][String(ordinal)]
        else { return false }
        if leading { return next + String(a.dropFirst()) == b }
        let stem = String(a.dropLast())
        return stem.last?.isNumber != true && stem + next == b
    }

    /// Empty parts mean malformed input. Preserve the exact whole message
    /// when unmarked. Otherwise every continuation belongs to its heading,
    /// including the last line. Only the prefix becomes unassigned slots.
    package static func sections(_ text: String) -> (parts: [String], evidence: Range<Int>) {
        let invalid = ([String](), 0..<0)
        guard text.utf8.count <= 32_768, !text.utf8.contains(0),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let markers else { return invalid }
        let value = text as NSString
        let matches = markers.matches(in: text, range: NSRange(location: 0, length: value.length))
        if matches.isEmpty { return ([text], 0..<0) }
        guard matches.count == 2, paired(matches[0], matches[1], in: value) else { return invalid }
        func part(_ start: Int, _ end: Int) -> String {
            value.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let a = matches[0].range.location
        let b = matches[1].range.location
        guard !part(NSMaxRange(matches[0].range), b).isEmpty,
              !part(NSMaxRange(matches[1].range), value.length).isEmpty else { return invalid }
        let prefix = part(0, a)
        let originals = [part(a, b), part(b, value.length)]
        return prefix.isEmpty ? (originals, 0..<2) : ([prefix] + originals, 1..<3)
    }
}
