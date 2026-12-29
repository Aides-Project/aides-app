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
        let layout = Self.sections(text)
        parts = layout.parts
        evidence = layout.evidence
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
        // A connective in the worker's instructions is not a reference
        // to a sibling whose source happens to contain the same connective.
        // Exempt only whole grammar words, never identifiers or amounts.
        let grammar: Set<String> = ["and", "the", "for", "with", "from", "that", "this",
                                    "each", "theirs", "their", "are", "has", "was", "its", "into"]
        let words = Set(Self.fold(goal).matches(of: /[\p{L}\p{N}_]+/).map { String($0.output) })
        var inspected = Set<String>()
        // Check independently of punctuation, case, width and invisible
        // separators. CJK words need windows instead of ASCII token boundaries.
        for row in withheld {
            if visible.contains(row) { continue }
            for token in Self.fold(row).matches(of: /\p{N}+|\p{Han}+|\p{L}{3,}/) {
                let word = String(token.output)
                guard inspected.insert(word).inserted else { continue }
                if grammar.contains(word) && words.contains(word) { continue }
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
        var records = matches(boundary + "(" + list + label + ")")
        if records.count < 2 {
            // Revisions are row headers only at the start of a line. Dates,
            // labels after commas and "replaces Rev …" remain part of the
            // row. A revision field inside a named source stays inside it.
            let revision = #"(?:(?i:(?:rev(?:ision)?\.?|version)(?=[ \t\d#:：])|v(?=\d))|修订(?:号|版)?|版本)[ \t]*[#：:]?[ \t]*[A-Za-z0-9一二三四五六七八九十][A-Za-z0-9._-]{0,18}(?=[ \t,，:：|（(、—\-]|$)"#
            let headers = matches(#"(?:^|[\r\n])[ \t]*("# + list + revision + ")")
            if headers.count > 1 { records = headers }
        }
        if records.count < 2 {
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
        guard records.count > 1, let first = records.first, let last = records.last else {
            // Repeated unlabelled lines cannot be represented by this menu.
            // A valid shared question otherwise keeps its exact byte sequence.
            return text.split(whereSeparator: \.isNewline).count > 12 ? empty : original
        }
        guard records.count <= 12 else { return empty }
        let shared = #"(?:(?i:(?:shared|common|overall|combined|total|our) (?:all-in )?(?:budget|cap|limit|constraints?|requirements?|deadline)|(?:we|(?:our|the) (?:team|client|customer|buyer)) (?:needs?|requires?|must have) (?:at least|at most|no more than|a minimum of|a maximum of|\d)|budget|compare|summari[sz]e|show|report|please|only |do not |never |which |how |answer |return |no other )|共同|总预算|预算|总上限|(?:我们|我方|团队|客户)(?:需要|要求|至少|最多)|最低要求|统一|比较|对比|请|不要|不得|最多|只能|只需|最后|分别|哪[个份项家]|要求[：:])"#
        let suffix = matches(boundary + "(" + shared + ")").first { $0.location > last.location }
        let endOfRecords = suffix?.location ?? value.length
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
        if let suffix { parts.append(part(from: suffix.location, to: value.length)) }
        return (parts, evidence)
    }
}
