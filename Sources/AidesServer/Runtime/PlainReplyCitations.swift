import Foundation

/// A Markdown citation-shaped suffix is decoration, never a source grant
/// or a claim-to-source link. The host builds the source list separately.
enum PlainReplyCitations {
    static func clean(_ answer: String, keys: Set<String>, question: String) -> String {
        guard !keys.isEmpty, answer.contains("R") else { return answer }

        // A name in the user's text or a Markdown reference definition can
        // be a literal even at the end of a sentence. Keep every occurrence.
        var candidates = keys
        for word in question.matches(of: /(?:^|[^A-Za-z0-9_])(R[0-9]+)(?![A-Za-z0-9_])/) {
            candidates.remove(String(word.1))
        }
        for label in answer.matches(of: /(?im)^[ \t>]*\[(r[0-9]+)\]:/) {
            candidates.remove(label.1.uppercased())
        }
        guard !candidates.isEmpty else { return answer }

        let text = Array(answer)
        var result = ""
        var start = 0, i = 0
        var lineStart = true
        let punctuation = ".,!?;，。！？；、"
        while i < text.count {
            let c = text[i]
            if c.isNewline { lineStart = true; i += 1; continue }
            if lineStart, text[i...].starts(with: "    ") || c == "\t" {
                while i < text.count, !text[i].isNewline { i += 1 }
                continue
            }
            lineStart = false
            if let end = literalEnd(text, at: i) { i = end; continue }

            // Keep the original reserved-word rule for standalone keys.
            // User names, code, links and formulas are outside that rule.
            if c == "R", i == 0 || text[i - 1].isWhitespace {
                let word = i
                i += 1
                while i < text.count, text[i].isNumber { i += 1 }
                let standalone = i == text.count || text[i].isWhitespace ||
                    (punctuation.contains(text[i]) && (i + 1 == text.count || text[i + 1].isWhitespace))
                if standalone, candidates.contains(String(text[word..<i])),
                   !isOperand(text, word..<i) {
                    result += text[start..<word]
                    start = i
                }
                continue
            }
            guard c == "[" else { i += 1; continue }
            let opening = i
            var matched = true
            repeat {
                let key = i + 1
                i = endOfPair(text, at: i, close: "]")
                if text[i - 1] != "]" || !candidates.contains(String(text[key..<(i - 1)])) { matched = false }
            } while i < text.count && text[i] == "["
            if i < text.count, text[i] == "(" { i = endOfPair(text, at: i, close: ")"); continue }
            guard matched, opening > start else { continue }
            let space = text[opening - 1] == " "
            let cut = space ? opening - 1 : opening
            guard cut > 0, cut >= start else { continue }
            let previous = text[cut - 1]
            let boundary = cut == start || punctuation.contains(previous)
            let followsProse = previous.unicodeScalars.first?.properties.isIdeographic == true ||
                (space && (previous.isLetter || previous.isNumber || "*”’)]".contains(previous)))
            guard boundary || followsProse else { continue }
            if !boundary, previous != "*", isOperand(text, opening..<i) { continue }
            if i < text.count, !text[i].isNewline, !punctuation.contains(text[i]) {
                guard text[i].isWhitespace, boundary || text[i...].starts(with: " [R") else { continue }
            }
            result += text[start..<cut]
            start = i
        }
        guard start > 0 else { return answer }
        result += text[start...]
        return result
    }

    private static func isOperand(_ text: [Character], _ range: Range<Int>) -> Bool {
        let operators = "=+-*/^%×−÷±≈≠≤≥"
        let left = text[..<range.lowerBound].last { $0 != " " && $0 != "\t" }
        let right = text[range.upperBound...].first { $0 != " " && $0 != "\t" }
        return left.map(operators.contains) == true || right.map(operators.contains) == true
    }

    // Read complete (possibly nested) Markdown labels and destinations.
    // Consume an ambiguous or unclosed one verbatim, without rescanning.
    private static func endOfPair(_ text: [Character], at i: Int, close: Character) -> Int {
        var depth = 1, p = i + 1
        while p < text.count, depth > 0 {
            if text[p] == "\\" { p = min(p + 2, text.count); continue }
            if text[p] == text[i] { depth += 1 }
            if text[p] == close { depth -= 1 }
            p += 1
        }
        return p
    }

    // Skip whole code spans and fences (including longer closing fences)
    // and math delimiters. An unclosed fence owns the rest of the answer.
    private static func literalEnd(_ text: [Character], at i: Int) -> Int? {
        let c = text[i]
        if c == ":", text[i...].starts(with: "://") {
            var p = i + 3
            while p < text.count, !text[p].isWhitespace { p += 1 }
            return p
        }
        if c == "`" || c == "~" {
            var p = i + 1
            while p < text.count, text[p] == c { p += 1 }
            let width = p - i
            if c == "~", width < 3 { return p }
            while p < text.count {
                guard text[p] == c else { p += 1; continue }
                let from = p
                while p < text.count, text[p] == c { p += 1 }
                if width < 3, p - from == width { break }
                if width >= 3, p - from >= width,
                   text[..<from].last(where: { $0 != " " && $0 != "\t" && $0 != ">" })?.isNewline == true,
                   text[p...].first(where: { $0 != " " && $0 != "\t" })?.isNewline != false { break }
            }
            return p
        }
        let close: String
        switch c {
        case "$": close = text[i...].starts(with: "$$") ? "$$" : "$"
        case "\\" where text[i...].starts(with: #"\["#): close = #"\]"#
        case "\\" where text[i...].starts(with: #"\("#): close = #"\)"#
        default: return nil
        }
        var p = i + close.count
        while p < text.count {
            if text[p...].starts(with: close) {
                // A price followed by math must not consume the math opener.
                if close == "$", text[p - 1].isWhitespace || (p + 1 < text.count && text[p + 1].isNumber) { break }
                return p + close.count
            }
            if close == "$", text[p].isNewline { break }
            p += 1
        }
        if close == "$", i + 1 < text.count, text[i + 1].isNumber { return i + 1 }
        return p
    }
}
