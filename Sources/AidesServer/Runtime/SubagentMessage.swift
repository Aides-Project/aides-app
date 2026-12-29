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
        let normalized = fold(text)
        return normalized.contains(/(?:不(?:要|用|准|得|许|需)|禁止|别|勿|无需).{0,9}(?:分工|委派|并行|拆分|子任务|子代理|助手|分派)|(?:自己|独自|单独)(?:回答|完成|处理)/) ||
            normalized.contains(/\b(?:no|do not|don't|don’t|never|without|avoid)\s+(?:(?:use|using|any|start|open|spawn|launch|create|ask)\s+){0,3}(?:delegat\w*|sub[- ]?(?:agent|task)s?|assistants?|parallel\w*)\b|\b(?:work|answer|do it) (?:alone|solo|yourself)\b/)
    }

    init(_ text: String) {
        original = text
        // A fully parsed exact-title question has a single shared literal.
        // In particular, quotes around the shared selector are not records.
        if case .bound = TitleReadIntent.parse(text) {
            parts = [text]
            evidence = 0..<0
            return
        }
        let rows = Self.clauses(text)
        parts = rows
        // Only short, explicit directives at the outside edges can be
        // shared. An instruction embedded between two records stays private.
        let first = rows.firstIndex { !Self.directive($0) } ?? rows.endIndex
        let last = rows.lastIndex { !Self.directive($0) }.map { $0 + 1 } ?? rows.endIndex
        evidence = first..<last
    }

    var canProject: Bool { !parts.isEmpty && (evidence.count <= 1 || !menu.isEmpty) }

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
        if source == nil && (evidence.isEmpty || (parts.count == 1 && !Self.hasFields(parts[0]))) {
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

    /// A short goal can name a check but must not copy a sibling's literals
    /// back into the request. Apply this to follow-ups as well. This is a
    /// disclosure guard, never the authorization decision for an operation.
    func allows(goal: String, source: String?) -> Bool {
        guard (1...360).contains(goal.utf8.count), !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !goal.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let visible = try? project(source: source) else { return false }
        if visible.utf8.elementsEqual(original.utf8) { return true }
        return Self.allows(goal, given: visible, withholding: evidence.map { parts[$0] })
    }

    /// Also apply the literal check to source data and sibling reports.
    /// This does not grant authority or replace filtering the payload.
    static func allows(_ goal: String, given visible: String, withholding withheld: [String]) -> Bool {
        let proposed = Self.compact(goal)
        let known = Self.compact(visible)
        let digits = Set(Self.fold(visible).matches(of: /[0-9]+/).map { String($0.output) })
        var inspected = Set<String>()
        // Check independently of punctuation, case, width and invisible
        // separators. CJK words need windows instead of ASCII token boundaries.
        for row in withheld {
            if visible.contains(row) { continue }
            for token in Self.fold(row).matches(of: /\p{N}+|\p{Han}+|\p{L}{3,}/) {
                let word = String(token.output)
                guard inspected.insert(word).inserted else { continue }
                if proposed.contains(word) {
                    let shared = word.first?.isNumber == true ? digits.contains(word) : known.contains(word)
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

    private static func fold(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                                              locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func compact(_ text: String) -> String {
        String(fold(text).filter { $0.isLetter || $0.isNumber })
    }

    private static func hasFields(_ text: String) -> Bool {
        text.contains(where: { ":：=「“\"{[|".contains($0) })
    }

    private static func directive(_ text: String) -> Bool {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.last == ":" || line.last == "：" { line.removeLast() }
        guard line.utf8.count <= 300, !hasFields(line) else { return false }
        // Two declarative values prefixed by the same imperative are still
        // two payloads. Restrict shared numeric text to overt constraints.
        if line.contains(where: \.isNumber) {
            return line.lowercased().contains(/^(?:only|limit|at most|no more than|do not|never|最多|不得|不要|仅限|不超过)/)
        }
        return line.lowercased().contains(/^(?:(?:please\s+)?(?:check|read|look up|tell|compare|compute|verify|review|analy[sz]e|show|find|report|list|summari[sz]e|identify|explain|cite|return|give|use|only|never|do not|don't|avoid|without|respect|which|what|how|can you|could you)\b|请|只[能允许用看读需查列要]|仅|不得|不要|禁止|勿|别|不能|核对|比较|对比|分别|分析|检查|验证|指出|计算|列出|总结|说明|找出|给出|判断|根据|用中文|用英文)/)
    }

    private static func clauses(_ text: String) -> [String] {
        guard text.utf8.count <= 32_768, !text.utf8.contains(0) else { return [] }
        var rows = [String]()
        var start = text.startIndex
        var position = start
        func emit(_ end: String.Index) {
            let row = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !row.isEmpty { rows.append(row) }
            start = end
        }
        while position < text.endIndex {
            let char = text[position]
            let next = text.index(after: position)
            let boundary = char.isNewline || "；;。！？|".contains(char) ||
                (".!?".contains(char) && (next == text.endIndex || text[next].isWhitespace))
            if boundary {
                let ordinal = char == "." && text[start..<position].contains(/^\s*(?:\d{1,2}|[A-Z])$/)
                if !ordinal { emit(next) }
            } else if (char == ":" || char == "：") && rows.isEmpty &&
                        text[start..<position].utf8.count <= 300 && directive(String(text[start..<position])) {
                emit(next)
            } else if char == "," || char == "，" || char == "/" {
                // A labelled pair can share a line. Decimal and thousands
                // separators are part of the original value.
                let tail = String(text[next...].prefix(40))
                let nextLabel = tail.contains(/^\s*[\p{L}][\p{L}\d _-]{0,22}[:：=]/)
                let nextValue = char != "/" && tail.contains(/^\s*\p{L}[\p{L} _-]{0,20}\d/) &&
                    text[start..<position].suffix(80).contains(where: \.isNumber)
                if nextLabel || nextValue { emit(next) }
            }
            if rows.count > 12 { return [] }
            position = next
        }
        emit(text.endIndex)
        guard rows.count <= 12 else { return [] }
        // A standalone section name belongs only to the first record
        // immediately below it. Do not join neighboring evidence bodies.
        var combined = [String]()
        var heading: String?
        for row in rows {
            let header = row.contains(/^(?:#{1,4}\s*)?(?:(?:[Mm]aterial|[Ss]ource|[Cc]ase|[Pp]lan|材料|资料|方案|记录)\s*)?[A-Z甲乙丙丁一二三四\d][:：]?$/)
            if let label = heading {
                if header { combined.append(label) }
                else { combined.append(label + "\n" + row) }
            } else if !header { combined.append(row) }
            heading = header ? row : nil
        }
        if let heading { combined.append(heading) }
        return combined
    }
}
