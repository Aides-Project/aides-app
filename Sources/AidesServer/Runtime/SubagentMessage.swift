import AidesCore
import Foundation

/// Attempt-local source IDs are ordinals in the immutable user input. The
/// original message stays intact for the parent. Neither planner nor worker
/// supplies text, byte offsets, or replacement instructions for this field.
struct SubagentMessage: Sendable {
    private let original: String
    private let parts: [String]
    private let evidence: Range<Int>

    /// Negative user controls can suppress the option. Positive instructions
    /// never start a job without a model proposal and a matching turn grant.
    static func declined(_ text: String) -> Bool {
        DelegationIntent.declined(text) || ListTitleComparison.declinesDelegation(text)
    }

    init(_ text: String) {
        original = text
        let layout = Self.sections(text)
        parts = layout.parts
        evidence = layout.evidence
    }

    var canProject: Bool { !parts.isEmpty && (evidence.count <= 1 || !menu.isEmpty) }

    /// Require the same two distinct headings in the projected source
    /// boundaries and in the unquoted, line-oriented outer request. An
    /// extra "quote" (including a verb) or a heading hidden inside quoted
    /// material makes this interpretation unavailable.
    func hasQuoteHeadings(in direct: String) -> Bool {
        guard evidence == 1..<3, !menu.isEmpty,
              direct.lowercased().matches(of: /\bquote\b/).count == 2,
              RecallPolicy.direct(parts[0]).lowercased().contains(/\b(?:compare|recommend|evaluate|which)\b|比较|对比|推荐/)
        else { return false }
        func label(_ line: String) -> String? {
            guard let match = line.prefixMatch(of: /[ \t]*Quote[ \t]+([A-Z]|[0-9]{1,2})[ \t]*[:：]/)
            else { return nil }
            return String(match.1)
        }
        let bound = parts[evidence].compactMap(label)
        return Set(bound).count == 2 &&
            direct.split(whereSeparator: \.isNewline).compactMap { label(String($0)) } == bound
    }

    /// A compact data pair such as A: ... and B: ... is also an embedded
    /// source pair in Home. A list of numeric requirements, numbered steps
    /// or requests addressed to the selected S1 and S2 is not such a pair.
    var hasPairedDataRows: Bool {
        guard evidence.count >= 2 else { return false }
        let keyed = evidence.filter { index in
            let row = parts[index]
            return row.contains(/^(?:[A-Z甲乙丙丁][ \t]*[:：=]|[A-Z][\p{L}-]+ \p{L}+ \d+ (?:of|out of) \d+)/)
        }
        return keyed.count > 1
    }

    /// Include this JSON as untrusted context data for the parent only.
    /// Excerpts identify positions, never grants or the actual child payload.
    var menu: String {
        guard evidence.count > 1 else { return "" }
        let list = evidence.enumerated().map { offset, index in
            ["source": "I\(offset + 1)", "preview": String(parts[index].prefix(28))]
        }
        guard let json = try? SubagentProtocol.json(list), json.utf8.count <= 2048 else { return "" }
        return json
    }

    /// A nil source is a selected component or document. For a mixed
    /// request that child receives only the common question and constraints.
    func project(source: String?) throws -> String {
        guard !parts.isEmpty else { throw SubagentProtocol.Invalid() }
        if source == "message" {
            guard evidence.count <= 1 else { throw SubagentProtocol.Invalid() }
            return original
        }
        if source == nil && evidence.isEmpty {
            return original
        }
        var chosen: Int?
        if let source {
            guard !menu.isEmpty,
                  let item = evidence.enumerated().first(where: { source == "I\($0.offset + 1)" })
            else { throw SubagentProtocol.Invalid() }
            chosen = item.element
        }
        let selected = parts.indices.compactMap { index in
            !evidence.contains(index) || index == chosen ? parts[index] : nil
        }
        guard !selected.isEmpty else { throw SubagentProtocol.Invalid() }
        // Keep original order and separators between sentences. Do not
        // splice the end of a constraint into the next retained literal.
        return selected.joined(separator: "\n")
    }

    /// Original spans only. A common constraint can be quoted under
    /// "message" but cannot establish a finding for a separate I source.
    func quoteSources(_ source: String) throws -> [(String, String)] {
        if source == "message" { return [(source, try project(source: source))] }
        guard !menu.isEmpty, let chosen = evidence.enumerated().first(where: { source == "I\($0.offset + 1)" })
        else { throw SubagentProtocol.Invalid() }
        let common = parts.indices.filter { !evidence.contains($0) }.map { ("message", parts[$0]) }
        return [(source, parts[chosen.element])] + common
    }

    /// A short goal can name a check but must not copy a sibling's literals
    /// back into the request. Apply this to follow-ups as well. This is a
    /// disclosure guard, never the authorization decision for an operation.
    func allows(goal: String, source: String?) -> Bool {
        guard (1...360).contains(goal.utf8.count), !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !goal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let visible = try? project(source: source) else { return false }
        if visible.utf8.elementsEqual(original.utf8) { return true }
        // The source is already bound by project(). A fixed host sentence
        // has no model-controlled slots, even when its words occur in data.
        if source?.hasPrefix("I") == true && goal.utf8.elementsEqual(SubagentProtocol.sectionCheck.utf8) { return true }
        return Self.allows(goal, given: visible, withholding: evidence.map { parts[$0] })
    }

    /// Also apply the literal check to source data and sibling reports.
    /// This does not grant authority or replace filtering the payload.
    static func allows(_ goal: String, given visible: String, withholding withheld: [String]) -> Bool {
        let proposed = Self.compact(goal)
        let known = Self.compact(visible)
        let digits = Set(Self.fold(visible).matches(of: /[0-9]+/).map { String($0.output) })
        // A connective in the worker's instructions is not a reference
        // to a sibling whose source happens to contain the same connective.
        // Exempt only whole grammar words, never identifiers or amounts.
        let grammar: Set<String> = ["and", "the", "for", "with", "from", "that", "this",
                                    "each", "theirs", "their", "are", "has", "was", "its", "into"]
        let words = Set(Self.fold(goal).matches(of: /[\p{L}\p{N}_]+/).map { String($0.output) })
        let codes = Set(Self.fold(goal).matches(of: /[a-z]+/).map { String($0.output) })
        let visibleWords = Set(Self.fold(visible).matches(of: /[\p{L}\p{N}_]+/).map { String($0.output) })
        // A shared count of 95 plus a visible price of 74.90 does not
        // establish 74.95. Compare complete numeric and currency literals
        // before the individual-token checks, including width variants.
        let protected = Self.amounts(visible)
        let named = Self.amounts(goal)
        var inspected = Set<String>()
        // Check independently of punctuation, case, width and invisible
        // separators. CJK words need windows instead of ASCII token boundaries.
        for row in withheld {
            if visible.contains(row) { continue }
            if !named.isEmpty {
                let privateAmounts = Self.amounts(row).subtracting(protected)
                if !privateAmounts.isDisjoint(with: named) { return false }
            }
            for token in row.precomposedStringWithCompatibilityMapping.matches(of: /[A-Za-z]+/) where
                token.output.wholeMatch(of: /[A-Z]{2}/) != nil {
                let code = fold(String(token.output))
                if !visibleWords.contains(code), codes.contains(code) || code == proposed { return false }
            }
            for token in Self.fold(row).matches(of: /\p{N}+|\p{Han}+|\p{L}{3,}/) {
                let word = String(token.output)
                guard inspected.insert(word).inserted else { continue }
                if grammar.contains(word) && words.contains(word) { continue }
                if proposed.contains(word) {
                    let shared = word.first?.isNumber == true ? digits.contains(word) :
                        (word.contains(/\p{Han}/) ? known.contains(word) : visibleWords.contains(word))
                    if !shared { return false }
                }
                if word.contains(/\p{Han}/) {
                    let chars = Array(word)
                    for (a, b) in zip(chars, chars.dropFirst()) {
                        let pair = String([a, b])
                        if inspected.insert(pair).inserted && proposed.contains(pair) && !known.contains(pair) { return false }
                    }
                }
            }
        }
        return true
    }

    private static func amounts(_ text: String) -> Set<String> {
        let normalized = fold(text)
            .replacingOccurrences(of: #"\p{Cf}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=[0-9])\h*([.,])\h*(?=[0-9])"#,
                                  with: "$1", options: .regularExpression)
        var values = Set<String>()
        for match in normalized.matches(of: /(?:(\p{Sc})\h{0,8})?([0-9]+(?:[.,][0-9]+)*)/) {
            let amount = String(match.2).replacingOccurrences(of: ",", with: ".")
            if amount.contains(".") || amount.contains(",") { values.insert(amount) }
            if let currency = match.1 { values.insert(String(currency) + amount) }
        }
        return values
    }

    private static func fold(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                                              locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func compact(_ text: String) -> String {
        String(fold(text).filter { $0.isLetter || $0.isNumber })
    }

    /// A section starts only at a source marker. All intervening text belongs
    /// to that source, including revisions, continued lines and internal
    /// punctuation. A sentence boundary alone never creates a source ID.
    private static func sections(_ text: String) -> (parts: [String], evidence: Range<Int>) {
        guard text.utf8.count <= 32_768, !text.utf8.contains(0),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return ([], 0..<0) }
        if case .bound = TitleReadIntent.parse(text) { return ([text], 0..<0) }
        return ComparisonLayout.sections(text) { original, records in
            switch footer(in: original, records: records) {
            case .absent: .absent
            case .ambiguous: .ambiguous
            case .common(let index): .common(index)
            }
        }
    }
}
