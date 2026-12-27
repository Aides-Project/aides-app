import Foundation

/// Preserve the complete delimited text for search, copy and native selection.
/// The additional attribute only changes how that text is typeset.
struct ChatMathSpan: AttributedStringKey {
    static let name = "aides.chat.math"
    struct Value: Hashable {
        let number: Int
        let display: Bool
    }
}

/// Protect TeX syntax (notably underscores, \\ and matrix separators) before
/// Foundation Markdown runs. Code and link destinations must not be rewritten.
struct ChatMathMarkdown {
    private(set) var markdown: String
    private var originals: [(text: String, display: Bool?)] = []
    private var marker = ""

    init(_ source: String) {
        markdown = source
        guard source.utf8.count <= 128 * 1024,
              source.contains("$") || source.contains(#"\("#) || source.contains(#"\["#) else { return }
        marker = "AIDES" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + "X"
        let chars = Array(source)
        var result = ""
        var start = 0
        var i = 0
        var bytes = 0
        var probes = chars.count * 3
        while i < chars.count, originals.count < 64, probes > 0 {
            let c = chars[i]
            // A relative reference destination may itself contain dollars.
            // A placeholder here would survive as part of the actual link.
            if c == "[", chars[safeMath: i + 1] != "^",
               chars[..<i].suffix(4).reversed().prefix(while: { !$0.isNewline }).allSatisfy(\.isWhitespace),
               let end = chars[(i + 1)..<min(chars.count, i + 1_001)].firstIndex(where: {
                   $0 == "]" || $0 == "[" || $0.isNewline
               }), chars[end] == "]", chars[safeMath: end + 1] == ":" {
                i = end + 2
                while i < chars.count, chars[i].isWhitespace, !chars[i].isNewline { i += 1 }
                if chars[safeMath: i]?.isNewline == true { i += 1 }
                while i < chars.count, !chars[i].isNewline { i += 1 }
                continue
            }
            if c == "`" || c == "~" {
                var end = i + 1
                while end < chars.count, chars[end] == c { end += 1 }
                let length = end - i
                if c == "~", length < 3 { i = end; continue }
                // Skip inline code and fenced code, including unclosed fences.
                var p = end
                while p < chars.count {
                    if chars[p] != c { p += 1; continue }
                    let from = p
                    while p < chars.count, chars[p] == c { p += 1 }
                    if p - from == length || (length >= 3 && p - from > length) { break }
                }
                i = p
                continue
            }
            if c == "]", chars[safeMath: i + 1] == "(" {
                i += 2
                var depth = 1
                while i < chars.count, depth > 0, !chars[i].isNewline {
                    if chars[i] == "\\" { i += 2; continue }
                    if chars[i] == "(" { depth += 1 }
                    if chars[i] == ")" { depth -= 1 }
                    i += 1
                }
                continue
            }
            if c == ":", chars[i...].starts(with: "://") {
                while i < chars.count, !chars[i].isWhitespace { i += 1 }
                continue
            }
            if c == "<", let next = chars[safeMath: i + 1], next.isLetter {
                while i < chars.count, chars[i] != ">", !chars[i].isWhitespace { i += 1 }
                continue
            }
            guard c == "$" || c == "\\" else { i += 1; continue }
            let next = chars[safeMath: i + 1]
            if c == "\\", next != "(" && next != "[" { i += 2; continue }
            let display = c == "$" ? next == "$" : next == "["
            let width = c == "$" && !display ? 1 : 2
            let closing = c == "$" ? (display ? "$$" : "$") : (display ? #"\]"# : #"\)"#)
            let body = i + width
            if width == 1 && (next?.isWhitespace != false || chars[safeMath: i - 1]?.isNumber == true) {
                i += 1
                continue
            }
            var j = body
            var nested = 0
            var markdownEscape = false
            // Keep a closed, oversized expression intact for the error reader.
            // The parser still rejects anything beyond its 4096-byte limit.
            while j < chars.count, j - body <= 16 * 1024, probes > 0 {
                probes -= 1
                if chars[j...].starts(with: closing) { break }
                if !display && chars[j].isNewline || chars[j] == "`" || chars[j] == "$" { break }
                if c == "\\" {
                    // A later formula owns its own closer. If we never find
                    // one for this opener, an ordinary balanced "[…]" or
                    // "(…)" is Markdown escaping, not an unfinished formula.
                    if chars[j] == "\\", chars[safeMath: j + 1] == next { break }
                    if chars[j] == next { nested += 1 }
                    if chars[j] == (display ? "]" : ")") {
                        if nested == 0 { markdownEscape = true }
                        else { nested -= 1 }
                    }
                }
                j += chars[j] == "\\" ? 2 : 1
            }
            guard j < chars.count, j > body, chars[j...].starts(with: closing),
                  width > 1 || (!chars[j - 1].isWhitespace && chars[safeMath: j + 1]?.isNumber != true) else {
                if !markdownEscape && (c == "\\" || display || next?.isNumber != true) {
                    // Protect an incomplete expression up to the next independent
                    // Markdown or math opener. Don't let Markdown discard TeX
                    // escapes while waiting for another streamed token.
                    var end = body
                    while end < min(j, chars.count), !chars[end].isNewline,
                          !["[", "*", "~", "<"].contains(chars[end]) {
                        if chars[end] == "\\", let after = chars[safeMath: end + 1] {
                            if after == "(" || after == "[" || after.isNewline { break }
                            end += 2
                        } else {
                            end += 1
                        }
                    }
                    let unfinished = String(chars[i..<end])
                    bytes += unfinished.utf8.count
                    guard bytes <= 16 * 1024 else { break }
                    result += String(chars[start..<i]) + marker + String(originals.count) + "Z"
                    originals.append((unfinished, nil))
                    start = end
                    i = end
                    continue
                }
                i += width
                continue
            }
            let text = String(chars[i..<(j + width)])
            bytes += text.utf8.count
            guard bytes <= 16 * 1024 else { break }
            result += String(chars[start..<i]) + marker + String(originals.count) + "Z"
            originals.append((text, display))
            i = j + width
            start = i
        }
        if !originals.isEmpty { markdown = result + String(chars[start...]) }
    }

    func restore(_ input: AttributedString) -> AttributedString {
        guard !originals.isEmpty else { return input }
        var output = AttributedString()
        for run in input.runs {
            let value = input[run.range]
            let text = String(value.characters)
            guard text.contains(marker) else { output.append(AttributedString(value)); continue }
            let blocked = run.link != nil || run.imageURL != nil || run.inlinePresentationIntent?.contains(.code) == true ||
                run.presentationIntent?.components.contains { if case .codeBlock = $0.kind { true } else { false } } == true
            var rest = text[...]
            while let range = rest.range(of: marker) {
                output.append(AttributedString(String(rest[..<range.lowerBound]), attributes: run.attributes))
                rest = rest[range.upperBound...]
                guard let end = rest.firstIndex(of: "Z"), let number = Int(rest[..<end]), originals.indices.contains(number)
                else { output.append(AttributedString(marker, attributes: run.attributes)); continue }
                let original = originals[number]
                var formula = AttributedString(original.text, attributes: run.attributes)
                if !blocked, let display = original.display {
                    formula[ChatMathSpan.self] = .init(number: number, display: display)
                }
                output.append(formula)
                rest = rest[rest.index(after: end)...]
            }
            output.append(AttributedString(String(rest), attributes: run.attributes))
        }
        return output
    }
}

private extension Array where Element == Character {
    subscript(safeMath i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
