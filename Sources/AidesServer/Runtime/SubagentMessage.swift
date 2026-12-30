import AidesCore
import Foundation

/// The general planner has no authority to partition text. The reviewed
/// shared input is atomic. A selected document or operation contributes a
/// separate, checked reference. Only InlineComparisonStep accepts I1 / I2.
struct SubagentMessage: Sendable {
    private let original: String

    init(_ text: String) { original = text }

    var canProject: Bool { ComparisonLayout.permitsWholeReview(original) }

    func project(source: String?) throws -> String {
        guard canProject, source == nil || source == "message" else { throw SubagentProtocol.Invalid() }
        return original
    }

    func quoteSources(_ source: String) throws -> [(String, String)] {
        [(source, try project(source: source))]
    }

    func allows(goal: String, source: String?) -> Bool {
        (1...360).contains(goal.utf8.count) && !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !goal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            (try? project(source: source)) != nil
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
}
