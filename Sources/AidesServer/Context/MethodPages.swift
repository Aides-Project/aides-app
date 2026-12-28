import AidesCore
import Foundation

/// A method can make a proposed list read inconsistent, never grant it.
/// Only a separately verified user decision can disambiguate a choice.
/// Keep this separate from the user's explicit page size and completion proof.
struct MethodPages: Sendable {
    private var source: UUID?
    private var mixed = false
    private var sizes: Set<Int> = []
    private var alternatives: [String: Int] = [:]
    private var decision: (UUID, String)?
    private var replacement: Int?
    private var account: String?
    private(set) var pendingRevision = false
    private(set) var target: SourceLocation?

    var requiresChoice: Bool { mixed || sizes.count > 1 }
    var boundChoice: Bool { replacement == nil && selected != nil }
    var selected: Int? {
        guard !mixed, !pendingRevision else { return nil }
        if target != nil { return replacement }
        guard sizes.count > 1 else { return nil }
        if let replacement, alternatives.isEmpty { return replacement }
        guard Set(alternatives.values) == sizes else { return nil }
        if let (id, label) = decision { return source == id ? alternatives[label] : nil }
        return account.flatMap { alternatives[$0] }
    }

    mutating func bind(_ text: String, to skill: UUID, for question: String) {
        // The caller has already checked the precise message, revision, role
        // and its relationship to this turn. Match the entire selected value.
        let body = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
            .replacingOccurrences(of: ReadConditions.correction, with: "", options: .regularExpression)
            .replacingOccurrences(of: ReadConditions.nominal, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^to (?:use|choose|take|select) "#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:(?:(?:i|we) )?(?:choose|chose|pick|picked|selected|prefer|switch to|use|take) |(?:我(?:们)?)?(?:现在|最后|最终|就)?(?:选(?:择|定)?|改[成为用]|换成|用|采用|(?:约定|决定)(?:的)?是))"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^the | (?:instead|after all)$"#, with: "", options: .regularExpression)
        decision = (skill, body)
        // The user may include the dimension named in this very request.
        // Never shorten an account, a matching complete value, or an
        // uncorroborated suffix. Multiple dimensions are ambiguous.
        guard alternatives[body] == nil, let space = body.lastIndex(of: " ") else { return }
        let dimensions = question.lowercased().matches(of: /\b(?:agreed|chosen|selected) ([a-z-]+)\b/)
        guard dimensions.count == 1, let dimension = dimensions.first,
              body[body.index(after: space)...] == dimension.1 else { return }
        let label = String(body[..<space])
        if alternatives[label] != nil { decision = (skill, label) }
    }

    // The host must already have resolved the one eligible list. A guide
    // cannot choose an account by itself, including by a title prefix.
    mutating func matchAccount(_ label: String) {
        account = label.trimmingCharacters(in: .whitespaces).lowercased()
    }

    mutating func observe(_ direct: String, from skill: UUID, supplement: Bool, required: Bool,
                          lists: [ComponentContextRead]) {
        guard !mixed else { return }
        let text = direct.lowercased()
        var counts = ReadConditions.pageCounts(text)
        for m in text.matches(of: /\blimit\s*[:=]?\s+([0-9]{1,18}|[a-z-]{1,20})\b/) {
            guard let n = Int(m.1) ?? ReadConditions.smallCounts[String(m.1)],
                  !counts.contains(where: { $0.0.overlaps(m.range) }) else { continue }
            counts.append((m.1.startIndex..<m.1.endIndex, n))
        }
        // An appendix can narrow an existing grant. An optional example,
        // a revoked quantity or an unresolved condition cannot activate it.
        if supplement, source == skill, pendingRevision {
            guard required, sizes.count == 1, let old = sizes.first, counts.count == 1,
                  let (range, n) = counts.first, (1...500).contains(n),
                  let operation = Self.revisedPage(text, range: range, retiring: old, in: lists) else { return }
            replacement = n
            target = operation.location
            pendingRevision = false
            return
        }
        if supplement, source == skill,
           text.contains(/\b(?:revoked|withdrawn|pending confirmation)\b|(?:作废|撤销|待确认)/) {
            pendingRevision = true
            return
        }
        guard !counts.isEmpty else { return }
        if let source, source != skill { mixed = true; return }
        source = skill
        let separators = "。！？.!?，,；;\n"
        // A shared verb can govern two complete "count for label"
        // clauses. Match the entire sentence before removing either count.
        if counts.count == 2, sizes.isEmpty, counts.allSatisfy({ (1...500).contains($0.1) }) {
            counts.sort { $0.0.lowerBound < $1.0.lowerBound }
            let lower = text[..<counts[0].0.lowerBound].lastIndex { separators.contains($0) }
                .map { text.index(after: $0) } ?? text.startIndex
            let upper = text[counts[1].0.upperBound...].firstIndex { separators.contains($0) } ?? text.endIndex
            var sentence = text[lower..<upper]
            for count in counts.reversed() { sentence.replaceSubrange(count.0, with: "#") }
            if let pair = sentence.wholeMatch(of: /\s*(?:read|inspect|take|use|check) (?:the first )?# for (?:the )?([a-z0-9][a-z0-9 -]{0,63}) and (?:the first )?# for (?:the )?([a-z0-9][a-z0-9 -]{0,63})\s*/) {
                let first = String(pair.1), second = String(pair.2)
                guard first != second else { mixed = true; return }
                alternatives = [first: counts[0].1, second: counts[1].1]
                sizes = Set(alternatives.values)
                return
            }
        }
        for (range, n) in counts {
            guard n > 0, n <= 500, alternatives.count < 16 else { mixed = true; return }
            let prefix = text[..<range.lowerBound].suffix(160)
            let p = prefix.lastIndex { separators.contains($0) }.map { text.index(after: $0) } ?? prefix.startIndex
            let before = text[p..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            // A draft to be sent or saved elsewhere in the guide is
            // unrelated. Only a provisional quantity in this clause counts.
            if !supplement, before.contains(/\b(?:draft|provisional|tentative)\b|暂定|草案/) {
                pendingRevision = true
            }
            let after = text[range.upperBound...].prefix(160).prefix { !separators.contains($0) }
                .trimmingCharacters(in: .whitespaces)

            // An explicit replacement in the same method's required appendix
            // can retire its sole earlier size. Never use last-number-wins.
            if supplement, counts.count == 1, sizes.count == 1, alternatives.isEmpty,
               let old = after.wholeMatch(of: /instead of ([0-9]+|[a-z-]+)/),
               let retired = Int(old.1) ?? ReadConditions.smallCounts[String(old.1)], sizes.contains(retired),
               before.wholeMatch(of: /(?:(?:final )?(?:correction|update): )?(?:inspect|read|use)(?: the first| limit)?/) != nil {
                replacement = n
            } else if replacement != nil { mixed = true; return }
            sizes.insert(n)
            let label: String
            if let subject = after.wholeMatch(of: /for (?:the )?([a-z0-9][a-z0-9 -]{0,63})/),
               before.wholeMatch(of: /(?:read|inspect|take|use)(?: (?:the first|first|limit|exactly))?/) != nil {
                label = String(subject.1)
            } else if !after.isEmpty && after != "记录" { continue }
            else if let subject = before.wholeMatch(of: /([a-z0-9][a-z0-9 -]{0,63}|[\p{Han}]{1,32})[：:]/) {
                label = String(subject.1)
            } else if let en = before.wholeMatch(of: /(?:for (?:the )?([a-z0-9][a-z0-9 -]{0,63})|([a-z0-9][a-z0-9 -]{0,63}):) (?:use|read|inspect|take)(?: (?:the first|first|limit|exactly))?/) {
                label = String(en.1 ?? en.2 ?? "")
            } else if let zh = before.wholeMatch(of: /([\p{Han}a-z0-9-]{1,32}?)[：:]?\s*(?:查[看阅]?|取|读[取]?|使用)前?/) {
                label = String(zh.1)
            } else { continue }
            if let existing = alternatives[label], existing != n { mixed = true; return }
            alternatives[label] = n
        }
    }

    /// Accept a complete, unconditional read directive in the sole required
    /// reference. Match only the current authorized operation, by full label
    /// or the exact operation identifier used as the counted noun.
    private static func revisedPage(_ text: String, range: Range<String.Index>, retiring old: Int,
                                    in lists: [ComponentContextRead]) -> ComponentContextRead? {
        let before = text[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let after = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".。"))
        let name: String
        if before.wholeMatch(of: /(?:(?:final )?(?:correction|update|updated): )?(?:inspect|read|use)(?: the first| first| limit)?/) != nil {
            if let change = after.wholeMatch(of: /instead of ([0-9]+|[a-z-]+)/) {
                guard (Int(change.1) ?? ReadConditions.smallCounts[String(change.1)]) == old else { return nil }
                name = ""
            } else if let from = after.wholeMatch(of: /(?:from|of|in) (?:the )?(.+)/) {
                name = String(from.1)
            } else if after.isEmpty { name = "" }
            else { return nil }
        } else if let zh = before.wholeMatch(of: /请?(?:读取|查阅|查看)\s*(.*?)\s*前?/),
                  after.isEmpty || after == "记录" {
            name = String(zh.1)
        } else { return nil }
        let noun = text[range].split(separator: " ").last.map(String.init)
        let matches = lists.filter { op in
            if name.isEmpty { return noun == op.id.lowercased() || lists.count == 1 }
            return name == op.descriptor["name"]?.text.lowercased() || name == op.id.lowercased()
        }
        return matches.count == 1 ? matches.first : nil
    }
}
