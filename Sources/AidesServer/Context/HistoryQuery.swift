import Foundation

/// History-only matching. Bound query preparation and count each distinct
/// term once, even when a whole paragraph was pasted repeatedly.
struct HistoryQuery {
    private let terms: [String: Int]
    private let literal: String
    private static let common: Set<String> = [
        "the", "and", "for", "are", "what", "which", "was", "this", "that", "have", "from",
        "is", "it", "of", "do", "to", "in", "or", "my", "me", "只回", "什么", "多少", "请问"
    ]

    init(_ query: String) {
        let q = String(query.prefix(1024)).lowercased()
        literal = q.utf8.count <= 256 ? q : ""
        var weights = [String: Int]()
        Self.enumerate(q) { term in
            guard weights.count < 64, !Self.common.contains(term),
                  term.count > 1 || q.count == 1 || term.first?.isNumber == true else { return }
            let identifier = term.contains("-") || term.contains(where: \.isNumber) && term.contains(where: \.isLetter)
            weights[term] = identifier ? 512 : term.first?.isNumber == true ? 6 : min(8, term.count)
        }
        terms = weights
    }

    private static func enumerate(_ text: String, _ visit: (String) -> Void) {
        var token = ""
        var previous: Character?
        func flush() {
            if !token.isEmpty && token.utf8.count <= 128 {
                if token.first == "-" || token.last == "-" {
                    visit(token.trimmingCharacters(in: CharacterSet(charactersIn: "-")))
                } else { visit(token) }
            }
            token = ""
        }
        for c in text {
            if !c.isASCII, let scalar = c.unicodeScalars.first?.value,
               (0x3400...0x9fff).contains(scalar) || (0x20000...0x323af).contains(scalar) {
                flush()
                if let previous { visit(String([previous, c])) }
                previous = c
            } else {
                previous = nil
                if c.isLetter || c.isNumber || c == "-" {
                    if token.utf8.count <= 128 { token.append(c) }
                } else { flush() }
            }
        }
        flush()
    }

    func score(_ text: String) -> Int {
        var ignored: [String] = []
        return score(text, matches: &ignored)
    }

    /// Weak evidence only for the first short follow-up to a matched pair.
    /// Require a word (or the same final ideograph in distinct phrases) to
    /// occur twice in the original. Do not fold identifiers in general search.
    static func repeatsSubject(_ original: String, in response: String) -> Bool {
        let next = response.lowercased()
        let words = Set(next.split(whereSeparator: { !$0.isLetter }))
        var seen = Set<Substring>()
        var endings = [Character: Substring]()
        // A head can occur inside two clauses rather than at either end.
        // Require a repeated pair and an explicit possessive in the reply.
        var repeated = Set<String>()
        var found = false
        enumerate(original) { part in
            if part.count == 2, let last = part.last, last.unicodeScalars.first?.properties.isIdeographic == true,
               !repeated.insert(part).inserted, next.contains(String(last) + "的") { found = true }
        }
        if found { return true }
        for word in original.lowercased().split(whereSeparator: { !$0.isLetter }) {
            if let end = word.last, end.unicodeScalars.first?.properties.isIdeographic == true {
                if let prior = endings[end], prior != word, next.contains(end) { return true }
                endings[end] = word
            } else if word.count >= 4, !common.contains(String(word)), !seen.insert(word).inserted,
                      words.contains(word) || words.contains(Substring(String(word) + "s")) { return true }
        }
        return false
    }

    func score(_ text: String, matches: inout [String]) -> Int {
        guard !terms.isEmpty || literal.count == 1 else { return 0 }
        let folded = text.lowercased()
        var remaining = terms
        var score = 0
        Self.enumerate(folded) { token in
            if let points = remaining.removeValue(forKey: token) {
                matches.append(token)
                score += points
            }
        }
        if !literal.isEmpty && (score > 0 || literal.count == 1) && folded.contains(literal) { score += 12 }
        return score
    }
}
