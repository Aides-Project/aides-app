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
        let empty = ([String](), 0..<0)
        guard text.utf8.count <= 32_768, !text.utf8.contains(0),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return empty }
        let original = ([text], 0..<0)
        if case .bound = TitleReadIntent.parse(text) { return original }
        let value = text as NSString
        let all = NSRange(location: 0, length: value.length)
        func matches(_ pattern: String) -> [NSRange] {
            guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
            return expression.matches(in: text, range: all).map { $0.range(at: 1) }
        }
        let boundary = #"(?:^|[\r\n。；;:：!?！？|，,]|[.][ \t]+)[ \t]*"#
        let list = #"(?:[-*•][ \t]+|#{1,5}[ \t]+)?"#
        let stem = #"(?:(?i:vendor|supplier|quote|offer|quotation|project|source|material|bid|record|option|case|plan|proposal|document|team|contract|report|item)[ \t]+|报价单?|供应商|项目|资料|材料|文档|方案|记录|报告|合同|团队|标书|来源)"#
        let index = #"(?:[A-Z甲乙丙丁一二三四五六七八九十]|\d{1,2})"#
        let mark = #"(?:[【\[(（]?[ \t]*"# + index + #"[ \t]*[】\])）]?)"#
        let name = #"(?:\p{L}[\p{L}\d_-]{0,24})"#
        let end = #"(?=[ \t]*(?:[，,:：=、.。|（(【\-—\r\n]|$)|[ \t]+(?i:rev(?:ision)?|v\d|version|报价|修订))"#
        let numbered = #"(?:\d{1,2}[.、)][ \t]+|[①②③④⑤⑥⑦⑧])"#
        let label = "(?:" + stem + "[ \t]*(?:" + mark + "|" + name + ")" + end +
            "|" + index + "(?:方|组|队|公司|号|家|厂商|报价单?|方案)" + end +
            "|" + mark + #"(?=[ \t]*[:：=、\r\n]|[ \t]*$)"# +
            #"|[【\[(（]"# + index + #"[】\])）]|"# + numbered + ")"
        // Recognize structural line headings before looking for inline keys.
        // A bracketed first document and named later documents belong in
        // the same menu. Do not leak the former as a shared preamble.
        let line = #"(?:^|[\r\n])[ \t]*"#
        let heading = #"(?:#{1,6}[ \t]+[^\r\n]{1,96}|【[^】\r\n]{1,64}】|\[[^\]\r\n]{1,64}\](?!\()|[A-Z][.)][ \t]+)"#
        let estimate = #"(?i:(?:first|second)[ \t]+(?:estimate|quote|offer|proposal))"# + end
        let strong = matches(line + "(" + heading + "|" + list + "(?:" + estimate + "|" + label + "))")
        var records = strong.count >= 2 ? strong : matches(boundary + "(" + list + label + ")")
        if records.count < 2 && strong.count == 1 { records = strong }
        if records.count < 2 {
            // Revisions are row headers only at the start of a line. Dates,
            // labels after commas and "replaces Rev …" remain part of the
            // row. A revision field inside a named source stays inside it.
            let revision = #"(?:(?i:(?:rev(?:ision)?\.?|version)(?=[ \t\d#:：])|v(?=\d))|修订(?:号|版)?|版本)[ \t]*[#：:]?[ \t]*[A-Za-z0-9一二三四五六七八九十][A-Za-z0-9._-]{0,18}(?=[ \t,，:：|（(、—\-]|$)"#
            let headers = matches(#"(?:^|[\r\n])[ \t]*("# + list + revision + ")")
            if headers.count > 1 {
                // A lone document heading containing multiple revision fields
                // must not turn its body or heading into a shared instruction.
                guard strong.isEmpty || headers.first?.location == strong.first?.location else { return empty }
                records = headers
            }
        }
        if records.count < 2 && strong.isEmpty {
            // Parallel rows need a repeated shape, not just a separator.
            // Prefer explicit headings over fields inside their sections.
            let field = #"(?:(?i:rev(?:ision)?|version|tax|tax rate|price|unit price|budget|shared budget|total|amount|quantity|cost|freight|title|date|name|owner|status|notes?|fields?|scope|limit|deadline|instructions?|requirements?)|版本|修订号?|税率?|单价|价格|数量|运费|总价|金额|预算|共同预算|要求|说明|限制|日期|截止时间|标题|姓名)"#
            let keyed = boundary + "(" + list + "(?!" + field + #"[ \t]*[:：=])"# +
                name + #"(?:[ \t]+(?i:rev(?:ision)?)[ \t]*\d+)?[ \t]*[:：=])"#
            let labels = matches(keyed)
            let ratio = matches(boundary + #"([A-Z][\p{L}-]{1,32}[ \t]+\p{L}{2,24}[ \t]+\d+(?:\.\d+)?[ \t]+(?:of|out of)[ \t]+\d+)"#)
            if labels.count > 1 { records = labels }
            else if ratio.count > 1 { records = ratio }
        }
        if records.isEmpty {
            // A paragraph break, unlike a sentence or decimal point, is an
            // explicit layout boundary. Require at least two separate blocks
            // of data after a preamble. Ambiguous long blocks stay with the
            // parent, never included wholesale in a document or table job.
            let paragraphs = matches(#"(?:\r?\n[ \t]*){2,}([^\s])"#)
            if paragraphs.count >= 2 {
                for (n, marker) in paragraphs.enumerated() {
                    let stop = n + 1 == paragraphs.count ? value.length : paragraphs[n + 1].location
                    let raw = value.substring(with: NSRange(location: marker.location, length: stop - marker.location))
                    guard raw.contains(/\d/) || raw.split(whereSeparator: \.isNewline).count >= 2 else { return empty }
                    records.append(marker)
                }
                guard records.count >= 2 else { return empty }
            }
        }
        // An unparsed quoted or fenced first source must never become a
        // common preamble just because later headings were recognised.
        let preamble = value.substring(to: records.first?.location ?? value.length)
        let quoted = preamble.split(whereSeparator: \.isNewline).filter { row in
            let line = row.trimmingCharacters(in: .whitespaces)
            return line.hasPrefix(">") || line.hasPrefix("~~~") || line.hasPrefix(String(repeating: "\u{60}", count: 3))
                || (line.contains(/^[“「『‘"']/) && line.contains(/[:：=\d]/))
        }
        guard quoted.isEmpty || (records.isEmpty && quoted.count == 1) else { return empty }
        guard (records.count > 1 || !strong.isEmpty), let first = records.first else {
            // Repeated unlabelled lines cannot be represented by this menu.
            // A valid shared question otherwise keeps its exact byte sequence.
            return text.split(whereSeparator: \.isNewline).count > 12 ? empty : original
        }
        guard records.count <= 12 else { return empty }
        // Source membership is fixed before any projection, citation or
        // goal check. A line or sentence that happens to look like a user
        // constraint is still part of the final document.
        let endOfRecords: Int
        switch Self.footer(in: text, records: records) {
        case .ambiguous: return empty
        case .common(let position): endOfRecords = position
        case .absent: endOfRecords = value.length
        }
        func part(from start: Int, to end: Int) -> String {
            value.substring(with: NSRange(location: start, length: end - start))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let prefix = part(from: 0, to: first.location)
        var parts = prefix.isEmpty ? [] : [prefix]
        let start = parts.count
        for (position, marker) in records.enumerated() {
            let stop = position + 1 == records.count ? endOfRecords : records[position + 1].location
            parts.append(part(from: marker.location, to: stop))
        }
        let evidence = start..<parts.count
        if endOfRecords < value.length { parts.append(part(from: endOfRecords, to: value.length)) }
        return (parts, evidence)
    }
}
