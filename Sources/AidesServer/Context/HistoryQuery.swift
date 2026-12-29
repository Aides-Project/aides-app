import Foundation

/// Bound query preparation and count each distinct
/// term once, even when a whole paragraph was pasted repeatedly.
struct HistoryQuery {
    private let terms: [String: Int]
    private let literal: String
    private let qualifiers: Set<String>
    private let ideographPairsOnly: Bool
    private static let common: Set<String> = [
        "the", "and", "for", "are", "what", "which", "was", "this", "that", "have", "from",
        "is", "it", "of", "do", "to", "in", "or", "my", "me", "只回", "什么", "多少", "请问"
    ]

    init(_ query: String) {
        let q = String(query.prefix(1024)).lowercased()
        literal = q.utf8.count <= 256 ? q : ""
        var weights = [String: Int]()
        Self.enumerate(q) { term in
            guard !term.isEmpty, weights.count < 64, !Self.common.contains(term) else { return }
            // isNumber includes ideographs such as 一, which are also letters.
            // A code requires a decimal digit and a separate letter.
            let digit = term.utf8.contains { (48...57).contains($0) }
            guard term.count > 1 || q.count == 1 || digit else { return }
            let identifier = digit && term.contains(where: \.isLetter)
            weights[term] = identifier ? 512 : digit ? 6 : min(8, term.count)
        }
        terms = weights
        ideographPairsOnly = (1...8).contains(weights.count) && weights.keys.allSatisfy {
            $0.unicodeScalars.count == 2 && $0.unicodeScalars.allSatisfy { (0x3400...0x9fff).contains($0.value) }
        }
        // A question may repeat the requested output type at the end.
        // That repetition cannot identify an otherwise unrelated subject.
        var tail = Set<String>()
        if weights.count >= 3, let stop = q.firstIndex(where:{ $0 == "?" || $0 == "？" }) {
            Self.enumerate(String(q[q.index(after:stop)...])) { term in
                if let weight = weights[term], weight < 512 { tail.insert(term) }
            }
        }
        qualifiers = tail
    }

    func onlyQualifiers(_ matched: [String]) -> Bool {
        !matched.isEmpty && terms.count - qualifiers.count >= 2 && matched.allSatisfy(qualifiers.contains)
    }

    /// Preserve intervening tokens for exact phrase comparisons.
    static func orderedWords(_ text: String) -> [String] {
        var words = [String]()
        enumerate(text.lowercased()) { words.append($0) }
        return words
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
        for raw in text {
            var c = raw
            if !raw.isASCII, let value = raw.unicodeScalars.first?.value, (0xff01...0xff5e).contains(value),
               raw.unicodeScalars.count == 1, let narrow = UnicodeScalar(value - 0xfee0) {
                c = Character(narrow)
            }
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

    var hasIdentifier: Bool { terms.values.contains(512) }
    var namesSubject: Bool { searchTerms.contains { terms[$0] != 512 } }
    var identifiers: Set<String> { Set(terms.keys.filter { terms[$0] == 512 }) }

    /// Optional library preselection uses complete tokens from the question,
    /// never output qualifiers or a word fragment in an unrelated file name.
    var searchTerms: [String] {
        Array(terms.keys.filter { !qualifiers.contains($0) && ($0.count > 2 ||
            $0.first?.unicodeScalars.first?.properties.isIdeographic == true) }
            .sorted().prefix(24))
    }

    func identifierSupport(in text: String) -> Int? {
        var hits = [String]()
        _ = score(text,matches:&hits)
        guard hits.contains(where:{ terms[$0] == 512 }) else { return nil }
        return hits.reduce(0) { $0 + (terms[$1] == 512 ? 0 : terms[$1] ?? 0) }
    }

    func coversSubject(_ hits: [String]) -> Bool { hits.count >= 2 && hits.count * 2 >= terms.count }

    /// An explicitly named subject outranks incidental matches inside a
    /// body. A lone generic word in a multi-term query cannot select facts.
    func factScore(topic: String, value: String) -> Int {
        guard !terms.isEmpty else { return 0 }
        var title = [String]()
        let heading = score(topic, matches:&title)
        let named = !title.isEmpty && (title.count >= 2 || title.count == terms.count ||
            title[0] == topic.lowercased() || terms[title[0]] == 512)
        var body = [String]()
        let detail = score(value, matches:&body)
        guard !onlyQualifiers(title + body) else { return 0 }
        let specific = body.contains { terms[$0] == 512 }
        if named || specific { return 1024 + heading + min(512,detail) }
        let words = body.filter { $0.first?.unicodeScalars.first?.properties.isIdeographic != true }
        let ideographs = body.count - words.count
        // A four-character shared prefix gives three overlapping bigrams.
        // Prefer the subject unless the body has independent evidence.
        guard words.count >= 2 || ideographs >= (topic.isEmpty ? 2 : 4) ||
            (!body.isEmpty && body.count == terms.count) else { return 0 }
        return heading + detail
    }

    /// Weak evidence only for the first short follow-up to a matched pair.
    /// Require a word (or the same final ideograph in distinct phrases) to
    /// occur twice in the original. Do not fold identifiers in general search.
    static func repeatsSubject(_ original: String, in response: String) -> Bool {
        let next = response.lowercased()
        let words = Set(next.split(whereSeparator: { !$0.isLetter }))
        var seen = Set<Substring>()
        var endings = [Character: Substring]()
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
        // Each adjacent Han pair is a complete term. For small queries,
        // locate the first occurrence of each directly, avoiding a new
        // String per character of every older paragraph. Fall through
        // on a partial grapheme (e.g. a variation selector).
        if ideographPairsOnly, folded.utf8.count >= 256 {
            var found = [(String.Index, String)]()
            var complete = true
            for term in terms.keys {
                guard let range = folded.range(of:term) else { continue }
                guard range.lowerBound.samePosition(in:folded) != nil,
                      range.upperBound.samePosition(in:folded) != nil, folded[range] == term else {
                    complete = false
                    break
                }
                found.append((range.lowerBound, term))
            }
            if complete {
                matches.append(contentsOf:found.sorted { $0.0 < $1.0 }.map(\.1))
                return found.count * 2 + (!found.isEmpty && !literal.isEmpty && folded.contains(literal) ? 12 : 0)
            }
        }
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
