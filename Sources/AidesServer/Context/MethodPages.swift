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

    var requiresChoice: Bool { mixed || sizes.count > 1 }
    var boundChoice: Bool { replacement == nil && selected != nil }
    var selected: Int? {
        guard !mixed, sizes.count > 1 else { return nil }
        if let replacement, alternatives.isEmpty { return replacement }
        guard Set(alternatives.values) == sizes else { return nil }
        if let (id, label) = decision { return source == id ? alternatives[label] : nil }
        return account.flatMap { alternatives[$0] }
    }

    mutating func bind(_ text: String, to skill: UUID) {
        // The caller has already checked the precise message, revision, role
        // and its relationship to this turn. Match the entire selected value.
        let body = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
            .replacingOccurrences(of: ReadConditions.correction, with: "", options: .regularExpression)
            .replacingOccurrences(of: ReadConditions.nominal, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^(?:(?:(?:i|we) )?(?:choose|chose|pick|picked|selected|prefer|switch to|use|take) |(?:我(?:们)?)?(?:现在|最后|最终|就)?(?:选(?:择|定)?|改[成为用]|换成|用|采用))"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^the | (?:instead|after all)$"#, with: "", options: .regularExpression)
        decision = (skill, body)
    }

    // The host must already have resolved the one eligible list. A guide
    // cannot choose an account by itself, including by a title prefix.
    mutating func matchAccount(_ label: String) {
        account = label.trimmingCharacters(in: .whitespaces).lowercased()
    }

    mutating func observe(_ direct: String, from skill: UUID, supplement: Bool) {
        guard !mixed else { return }
        let text = direct.lowercased()
        var counts = ReadConditions.pageCounts(text)
        for m in text.matches(of: /\blimit\s*[:=]?\s+([0-9]{1,18}|[a-z-]{1,20})\b/) {
            guard let n = Int(m.1) ?? ReadConditions.smallCounts[String(m.1)],
                  !counts.contains(where: { $0.0.overlaps(m.range) }) else { continue }
            counts.append((m.1.startIndex..<m.1.endIndex, n))
        }
        guard !counts.isEmpty else { return }
        if let source, source != skill { mixed = true; return }
        source = skill
        let separators = "。！？.!?，,；;\n"
        for (range, n) in counts {
            guard n > 0, n <= 500, alternatives.count < 16 else { mixed = true; return }
            let prefix = text[..<range.lowerBound].suffix(160)
            let p = prefix.lastIndex { separators.contains($0) }.map { text.index(after: $0) } ?? prefix.startIndex
            let before = text[p..<range.lowerBound].trimmingCharacters(in: .whitespaces)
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
            guard after.isEmpty || after == "记录" else { continue }
            let label: String
            if let en = before.wholeMatch(of: /(?:for (?:the )?([a-z0-9][a-z0-9 -]{0,63})|([a-z0-9][a-z0-9 -]{0,63}):) (?:use|read|inspect|take)(?: (?:the first|first|limit|exactly))?/) {
                label = String(en.1 ?? en.2 ?? "")
            } else if let zh = before.wholeMatch(of: /([\p{Han}a-z0-9-]{1,32}?)[：:]?\s*(?:查[看阅]?|取|读[取]?|使用)前?/) {
                label = String(zh.1)
            } else { continue }
            if let existing = alternatives[label], existing != n { mixed = true; return }
            alternatives[label] = n
        }
    }
}
