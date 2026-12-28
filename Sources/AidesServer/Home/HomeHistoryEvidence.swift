import Foundation

/// Metadata comes from an authorized user turn. A previous model answer
/// accompanies its user message, but can never establish an object or fact.
struct HomeHistoryTurn {
    let asksOnly: Bool
    let dense: Bool
    let material: Bool
    let relative: Bool
    let continues: Bool
    let keys: Set<String>

    init(_ text: String) {
        let line = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let dense = line.utf8.count > 2_048 || line.lazy.filter({ $0.isNewline }).prefix(8).count == 8
        self.dense = dense
        let asksOnly = line.contains(/^(?:what|which|when|where|whose|how|can you|could you)\b[^.?!]*\?$/) ||
            line.contains(/^[^。！？]+(?:多少|什么|哪[个里天])[^。！？]*[?？]$/)
        self.asksOnly = asksOnly
        // Repeating row identifiers in two unrelated tables are not a
        // cross-reference. An ID in the *current* question is tested against
        // each complete user message independently below.
        let ids = HistoryQuery(line).identifiers
        keys = ids.count <= 3 ? ids : []
        let edit = line.contains(/\b(?:correction|actually|instead|replace|changed?|wrong|withdraw\w*|cancel\w*|revoke\w*|not|no longer)\b|更正|改为|改成|换成|不是|不对|不要|撤[回销]|作废|有误|说错/)
        let decision = line.contains(/\b(?:accept|decline|approv|reject|adopt|choos|chos|confirm|agree)\w*\b|\b(?:keep|retain|unless|only if)\b|^(?:yes|no)\b|同意|拒绝|接受|采纳|选定|决定|确认|保留|继续沿用|不变|条件/)
        let binding = line.contains(/\b(?:make|replace|change|set)\s+(?:that|this)\b/) ||
            line.contains(/\b(?:it|its|those|these|them|same|above|former|latter|previous|earlier)\b|它|[这那]一?[个条项组串]|上述|前面|刚才|上面|上一|沿用|其余|其他条件/) ||
            line.contains(/\b(?:that|this)\b(?!\s+(?:is|was|the|my|our|a|an)\b)/)
        let assignment = HomeHistoryEvidence.assignsField(line)
        let literal = line.contains(/[0-9=“「]/) || line.contains("\"") || assignment
        let request = line.contains(/^(?:(?:please )?(?:list|sort|show|generate|print|summarize)\b|请?(?:列出|排序|生成|整理|总结))/)
        material = !asksOnly && !dense && ((literal && !request) || edit || decision)
        let boundary = HomeReplyHistory.freshTopic(line)
        // Bare assignments and changes follow the prior object. A name
        // given *to* an earlier value points back even in mid-sentence.
        relative = !boundary && !asksOnly && binding && (!dense || edit || decision)
        continues = !boundary && !asksOnly && !dense && (edit || assignment || decision ||
            line.contains(/^(?:它|这个|那个|其余|其他条件|\b(?:it|its|that|same)\b)/))
    }
}

struct HomeHistoryEvidence {
    /// Only user turns can identify an object or establish a correction.
    /// Field words shared by unrelated records do not identify their owner.
    private static let generic: Set<String> = [
        "did", "you", "tell", "said", "say", "give", "gave", "mentioned", "mention", "please", "recall",
        "remember", "previous", "earlier", "before", "about", "original", "exact", "wording", "again",
        "its", "now", "current", "latest", "final", "use", "can", "only", "answer", "return", "should",
        "remind", "exactly", "just", "wrote", "write", "told", "called", "provided", "assigned", "assign",
        "our", "were", "has", "had", "where", "when", "how", "one", "same", "first", "previously",
        "after", "then", "with", "without", "based", "using", "still", "also",
        "correction", "corrected", "change", "changed", "actually", "instead", "replace", "new", "last",
        "之前", "先前", "刚才", "前面", "上面", "原话", "说过", "提到", "记得", "当时", "现在", "目前",
        "最新", "最后", "原来", "最初", "那个", "这个", "给出", "告诉", "回答", "只需", "只说",
        "更正", "改为", "改成", "换成", "作废", "撤回"
    ]
    private static let fields: Set<String> = [
        "code", "number", "identifier", "id", "serial", "label", "tag", "reference", "name", "color", "colour",
        "date", "time", "address", "location", "quantity", "size", "amount", "price", "value", "version",
        "编号", "号码", "代号", "代码", "编码", "标号", "标签", "名称", "名字", "颜色", "日期", "时间",
        "地址", "位置", "数量", "大小", "金额", "价格", "数值", "版本"
    ]

    /// Strip the field and question framing before making Han bigrams.
    /// Otherwise a pair spanning the object and field can outscore a
    /// second mention of the same object with a different field.
    private static func subjectTerms(_ question: String, terms: [String]) -> Set<String> {
        var topic = String(question.prefix { $0 != "?" && $0 != "？" })
        for term in terms where term.first?.unicodeScalars.first?.properties.isIdeographic == true &&
            (generic.contains(term) || fields.contains(term)) {
            topic = topic.replacingOccurrences(of: term, with: " ")
        }
        topic = topic.replacing(/[我你的是什么多少吗呢]/, with: " ")
        return Set(HistoryQuery(topic).searchTerms).subtracting(generic).subtracting(fields)
    }

    /// A bare field assignment can introduce a value for the last object.
    /// It cannot name the object by itself.
    fileprivate static func assignsField(_ line: String) -> Bool {
        let body = line.replacing(/^\s*(?:the\s+)?/, with: "")
        return fields.contains { field in
            guard body.hasPrefix(field) else { return false }
            return String(body.dropFirst(field.count)).contains(/^\s*(?:[:=：为是]|is\b|was\b|reads\b)/)
        }
    }

    // Only a short, explicitly qualified noun is checked as a whole.
    // Words describing how to answer, a comparison, or an action can help
    // locate material without becoming required object attributes.
    private static func owner(_ text: String, names: Set<String>, fields: Set<String>) -> Set<String> {
        let question = text.prefix { $0 != "?" && $0 != "？" }
        for match in question.matches(of: /\b(?:my|our|the)\s+([a-z][a-z'-]+)\s+([a-z][a-z'-]+)(?=\s*[,.;!]|$)/) {
            let intro = question[..<match.range.lowerBound]
            guard match.0.hasPrefix("my ") || match.0.hasPrefix("our ") ||
                    intro.contains(/\b(?:for|of|to|about|give|gave|assign|assigned|call|called)\s+$/) else { continue }
            let pair = Set([String(match.1), String(match.2)])
            if pair.isSubset(of: names) { return pair }
        }
        for field in fields.sorted() where field.first?.unicodeScalars.first?.properties.isIdeographic == true {
            guard let start = question.range(of: field)?.lowerBound else { continue }
            let suffix = question[..<start].reversed().prefix {
                $0.unicodeScalars.first?.properties.isIdeographic == true && !"我的你把给在说为".contains($0)
            }
            guard (3...6).contains(suffix.count) else { continue }
            let parts = Set(HistoryQuery(String(suffix.reversed())).searchTerms)
            if parts.isSubset(of: names) { return parts }
        }
        return []
    }

    private let users: [HomeHistoryTurn]
    private let order: [Int]
    private let incomplete: Bool
    private let text: String
    private let earlier: Bool
    private let recall: Bool
    private let names: Set<String>
    private let identifiers: Set<String>
    private let qualification: Set<String>
    private let requestedFields: Set<String>
    private let subjects: [Set<String>]
    private let fieldMatches: [Int]
    private let namedAntecedents: [Int: Int]

    init(_ question: String, users: [String], order: [Int], incomplete: Bool) {
        self.users = users.map(HomeHistoryTurn.init)
        self.order = order
        self.incomplete = incomplete
        let text = question.lowercased()
        self.text = text
        let query = HistoryQuery(text)
        var terms = [String]()
        _ = query.score(text, matches: &terms)
        let fields = Self.fields.intersection(terms)
        requestedFields = fields
        let names = Self.subjectTerms(text, terms: terms)
        self.names = names
        identifiers = query.identifiers
        qualification = Self.owner(text, names: names, fields: fields)
        let hits = users.map { turn -> Set<String> in
            var matches = [String]()
            _ = query.score(turn, matches: &matches)
            return Set(matches)
        }
        let anchors = names.union(query.identifiers)
        let subjects = hits.map { $0.intersection(anchors) }
        self.subjects = subjects
        // A change qualified by a fronted subject can refer back to the
        // same named record across unrelated turns. A trailing field or
        // a bare "make that ..." cannot bridge a gap this way.
        var owners: [Int: Int] = [:]
        for index in users.indices where self.users[index].relative && index > 0 {
            let line = users[index].lowercased()
            guard let pivot = line.firstIndex(where: { ",，:：".contains($0) }) else { continue }
            let clause = String(line[..<pivot])
            guard clause.hasPrefix("for ") || clause.hasPrefix("regarding ") ||
                  line[pivot] == "：" || line[pivot] == ":" else { continue }
            let topic = subjects[index].intersection(HistoryQuery(clause).searchTerms)
            guard topic.count >= 2 || (!topic.isEmpty && topic == qualification) else { continue }
            let matches = (0..<index).filter { topic.isSubset(of: subjects[$0]) }
            if let exact = matches.last { owners[index] = exact }
        }
        namedAntecedents = owners
        fieldMatches = hits.indices.filter { !hits[$0].isDisjoint(with: fields) }

        let earlier = HomeReplyHistory.dependsOnEarlierTurns(text)
        self.earlier = earlier
        let authored = text.contains(/\b(?:did i (?:just )?(?:say|tell|give|write|mention|provide|call|choose|pick|ask|assign)|i (?:said|gave|told|mentioned|wrote)|my (?:exact|original|earlier|first|previous))\b|我(?:的原话|说过|提过|之前|刚才|先前|上次|提到|给过)|原话/)
        let personal = text.contains(/\b(?:my|our|its|that|those|earlier|previous)\b|我|之前|先前|上次|那个|它的|前面|刚才/)
        recall = authored || (!fields.isEmpty && (personal ||
            (!users.isEmpty && (incomplete || earlier || text.contains(/\b(?:was|were)\b/)))))
    }

    func required() -> Set<Int>? {
        guard !users.isEmpty else {
            return recall || HomeReplyHistory.requiresPriorEvenIfEmpty(text) || (incomplete && earlier) ? nil : []
        }
        if HomeReplyHistory.needsWholeThread(text) && incomplete { return nil }
        if text.contains(/\b(?:all previous|everything above|entire conversation)\b|所有|全部/) {
            return Set(users.indices)
        }
        let recent = text.contains(/\b(?:previous|last) (?:answer|reply|response|message|question)\b|did i just say|上一(?:轮|条|句)|刚才那句/)
        let first = text.contains(/\bfirst (?:answer|question|message)\b|第一(?:轮|条|句)/)
        if recent && requestedFields.isEmpty && identifiers.isEmpty && names.isEmpty { return [users.count - 1] }
        var seeds = Set<Int>()
        if first { seeds.insert(0) }
        if recent { seeds.insert(users.count - 1) }
        if !identifiers.isEmpty {
            guard identifiers.isSubset(of: Set(subjects.joined())) else {
                return recall || (incomplete && earlier) ? nil : []
            }
            seeds.formUnion(users.indices.filter { !subjects[$0].isDisjoint(with: identifiers) })
        } else {
            seeds.formUnion(objectMentions())
        }
        if seeds.isEmpty {
            if recall {
                guard names.isEmpty, fieldMatches.count == 1, !incomplete else { return nil }
                seeds.insert(fieldMatches[0])
            } else {
                if incomplete && HomeReplyHistory.requiresPriorEvenIfEmpty(text) { return nil }
                guard earlier else { return [] }
                seeds = Set(users.indices)
            }
        }
        // Strong qualifiers must be established by a single linked group,
        // even when several other records contain one of the same words.
        let scoped = recall && !requestedFields.isEmpty && !qualification.isEmpty && identifiers.isEmpty && !first && !recent
        var evidence = Set<Int>()
        for seed in seeds {
            guard let group = linked(seed) else { return nil }
            if !scoped || confirmsOwner(group) { evidence.formUnion(group) }
        }
        guard !evidence.isEmpty else { return nil }
        if recall && !first && !recent && evidence.allSatisfy({ users[$0].asksOnly }) { return nil }
        return evidence
    }

    /// A pasted table can share more query words than the original claim.
    /// Resolve the owner before using overlap as a tie breaker. Keep direct
    /// statements and later revisions even if they mention fewer words.
    private func objectMentions() -> Set<Int> {
        let matches = users.indices.filter { !subjects[$0].isEmpty }
        let named = matches.filter { !subjects[$0].isDisjoint(with: qualification) }
        let candidates = named.isEmpty ? matches : named
        let spoken = candidates.filter { !users[$0].dense && !users[$0].asksOnly }
        let pool = spoken.isEmpty ? candidates : spoken
        let best = pool.map { subjects[$0].count }.max() ?? 0
        var selected = Set(pool.filter {
            subjects[$0].count == best || subjects[$0].count >= 2 || users[$0].material || users[$0].relative
        })
        if !spoken.isEmpty {
            // A short amendment may name a long original. Restore the
            // source when the same subject distinguishes one table from
            // the rest. Repeated column headings make no such link.
            let tables = candidates.filter { users[$0].dense && !users[$0].asksOnly }
            for term in Set(selected.flatMap { subjects[$0] }) {
                let sources = tables.filter { subjects[$0].contains(term) }
                if sources.count == 1 { selected.insert(sources[0]) }
            }
        }
        return selected
    }

    private func confirmsOwner(_ indices: Set<Int>) -> Bool {
        let found = Set(indices.flatMap { subjects[$0] })
        let characters = Set<Character>(found.joined())
        return qualification.subtracting(found).allSatisfy { term in
            // A Han bigram across two distinct phrases need not occur
            // verbatim when the phrases are joined by a direct reference.
            term.unicodeScalars.allSatisfy { $0.properties.isIdeographic } && term.allSatisfy(characters.contains)
        }
    }

    /// Walk at most six real user positions. An exact value can connect a
    /// remote correction, whereas a pronoun requires an intact predecessor.
    private func linked(_ seed: Int) -> Set<Int>? {
        var group: Set<Int> = [seed]
        for _ in users.indices {
            let before = group
            let keys = Set(group.flatMap { users[$0].keys })
            for index in users.indices {
                let turn = users[index]
                if !turn.keys.isDisjoint(with: keys) { group.insert(index) }
                let repeats = !turn.keys.isEmpty && users.indices.prefix(index).contains {
                    !users[$0].keys.isDisjoint(with: turn.keys)
                }
                if repeats { continue }
                if let original = namedAntecedents[index] {
                    if group.contains(original) || group.contains(index) { group.formUnion([original, index]) }
                    continue
                }
                let follows = subjects[index].isEmpty && turn.continues && order[index] > 0
                if follows && group.contains(index - 1) { group.insert(index) }
                let pointsBack = turn.relative && (order[index] > 0 || turn.keys.isEmpty)
                guard group.contains(index), follows || pointsBack else { continue }
                guard index > 0, order[index] - order[index - 1] == 1 else { return nil }
                if recall && users[index - 1].asksOnly { return nil }
                group.insert(index - 1)
            }
            if before == group { break }
        }
        return group
    }
}
