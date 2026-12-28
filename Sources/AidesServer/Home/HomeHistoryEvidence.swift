import Foundation

/// Metadata comes from an authorized user turn. A previous model answer
/// accompanies its user message, but can never establish an object or fact.
struct HomeHistoryTurn {
    let asksOnly: Bool
    let dense: Bool
    let material: Bool
    let hasReference: Bool
    let relative: Bool
    let continues: Bool
    let keys: Set<String>
    let statement: String

    static var reference: Regex<Substring> {
        /\b(?:make|replace|change|set)\s+(?:that|this)\b|\b(?:it|its|those|these|them|same|above|former|latter|previous|earlier|prior)\b|它|[这那]一?[个条项组串]|上述|前面|刚才|上面|上一|沿用|其余|其他条件|\b(?:that|this)\b(?!\s+(?:is|was|the|my|our|a|an)\b)/
    }

    // Rows can contain model numbers, negatives and pronouns. Inspect
    // standalone declarations instead of treating pasted rows as dialogue.
    // Full text remains searchable for the question and is sent intact.
    private static func declarations(_ line: String) -> String {
        let rows = line.split(whereSeparator: \.isNewline)
        var unique: [Substring: Int] = [:]
        for (index, row) in rows.enumerated() where row.utf8.count <= 384 {
            guard !row.contains("|"), !row.contains("\t") else { continue }
            let stem = row.prefix(32).prefix { !$0.isNumber }
            guard stem.count >= 2 else { continue }
            unique[stem] = unique[stem] == nil ? index : -1
        }
        let indices = unique.values.filter { $0 >= 0 }
        guard indices.count <= 4 else { return "" }
        return indices.sorted().map { rows[$0] }.joined(separator: "\n")
    }

    init(_ text: String) {
        let full = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let dense = full.utf8.count > 2_048 || full.lazy.filter({ $0.isNewline }).prefix(8).count == 8
        self.dense = dense
        let line = dense ? Self.declarations(full) : full
        statement = line
        if line.isEmpty {
            self.asksOnly = false
            keys = []
            material = false
            hasReference = false
            relative = false
            continues = false
            return
        }
        let directive = !dense || line.contains(/(?:^|\n)(?:for [^,:\n]+[:,]\s+)?(?:correction|rename|accept|approve|reject|replace|withdraw|change|make that)\b|(?:^|\n)(?:更正|改名|更名|撤回|撤销|采纳|改为)/)
        let asksOnly = line.contains(/^(?:what|which|when|where|whose|how|can you|could you)\b[^.?!]*\?$/) ||
            line.contains(/^[^。！？]+(?:多少|什么|哪[个里天])[^。！？]*[?？]$/)
        self.asksOnly = asksOnly
        // Repeating row identifiers in two unrelated tables are not a
        // cross-reference. An ID in the *current* question is tested against
        // each complete user message independently below.
        let ids = HistoryQuery(line).identifiers
        keys = directive && ids.count <= 3 ? ids : []
        let edit = line.contains(/\b(?:correction|actually|instead|replace|changed?|wrong|withdraw\w*|cancel\w*|revoke\w*|not|no longer)\b|更正|改为|改成|换成|不是|不对|不要|撤[回销]|作废|有误|说错/)
        let decision = line.contains(/\b(?:accept|decline|approv|reject|adopt|choos|chos|confirm|agree)\w*\b|\b(?:keep|retain|unless|only if)\b|^(?:yes|no)\b|同意|拒绝|接受|采纳|选定|决定|确认|保留|继续沿用|不变|条件/)
        let assignment = HomeHistoryEvidence.assignsField(line)
        let literal = line.contains(/[0-9=“「]/) || line.contains("\"") || assignment
        let request = line.contains(/^(?:(?:please )?(?:list|sort|show|generate|print|summarize)\b|请?(?:列出|排序|生成|整理|总结))/)
        material = !asksOnly && !dense && ((literal && !request) || edit || decision)
        let boundary = HomeReplyHistory.freshTopic(line)
        // Bare assignments and changes follow the prior object. A name
        // given *to* an earlier value points back even in mid-sentence.
        // A pasted table cannot create a cross-turn edge just by its
        // wording. An independently selected declaration above those
        // rows must still supply, or point to, its own premise.
        let binding = !boundary && !asksOnly && line.contains(Self.reference)
        hasReference = binding
        relative = directive && binding
        continues = directive && !boundary && !asksOnly && (edit || assignment || decision ||
            line.contains(/^(?:它|这个|那个|其余|其他条件|\b(?:it|its|that|same)\b)/))
    }
}

struct HomeHistoryEvidence {
    enum Source: String, Codable, Sendable, Hashable {
        case wholeThread, fallback, position, field, identifier, object, sourceTable
        case sharedIdentifier, namedAntecedent, rename, predecessor, continuation
        case missingContext, missingIdentifier, missingSubject, missingPredecessor, unknownOwner, unsupported
    }

    #if DEBUG
    private final class Attributions {
        var emitted = Set<HomeReplyHistory.Attribution>()
    }
    private let attributions = HomeReplyHistory.attribution == nil ? nil : Attributions()
    #endif

    private func note(_ source: Source, _ index: Int? = nil, related: Int? = nil) {
        #if DEBUG
        guard let attributions, let record = HomeReplyHistory.attribution else { return }
        let event = HomeReplyHistory.Attribution(position: index.map { order[$0] }, source: source,
                                                 relatedPosition: related.map { order[$0] })
        if attributions.emitted.insert(event).inserted { record(event) }
        #endif
    }

    private(set) var missing: Source?
    private(set) var missingPosition: Int?

    private mutating func refuse(_ source: Source, _ index: Int? = nil) -> Set<Int>? {
        missing = source
        missingPosition = index.map { order[$0] }
        note(source, index)
        return nil
    }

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
    static func subjectTerms(_ question: String, terms: [String]) -> Set<String> {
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
        for match in question.matches(of: /\b(?:my|our|the|for|about)\s+([a-z][a-z'-]+)\s+([a-z][a-z'-]+)(?=\s*[,.;!]|\s+[a-z]+$|$)/) {
            let intro = question[..<match.range.lowerBound]
            let suffix = question[match.range.upperBound...].trimmingCharacters(in: .whitespaces)
            let ownerOfField = fields.contains(suffix)
            if suffix.first?.isLetter == true && !ownerOfField { continue }
            guard ownerOfField || match.0.hasPrefix("my ") || match.0.hasPrefix("our ") ||
                    match.0.hasPrefix("for ") || match.0.hasPrefix("about ") ||
                    intro.contains(/\b(?:for|of|to|about|give|gave|assign|assigned|call|called)\s+$/) else { continue }
            let pair = Set([String(match.1), String(match.2)])
            if pair.isSubset(of: names) { return pair }
        }
        for field in fields.sorted() where field.first?.unicodeScalars.first?.properties.isIdeographic == true {
            guard let start = question.range(of: field)?.lowerBound else { continue }
            // A verb in the relative clause before 的 is not an
            // attribute of the noun. Directional complements also give
            // the subject a different order from the original statement.
            let clause = String(question[..<start]).replacing(
                /(?:设定|指定|约定|选定|确定|定下|选择|给出|分配|定|选|留|给)?的$/, with: "")
            let suffix = clause.reversed().prefix {
                $0.unicodeScalars.first?.properties.isIdeographic == true && !"我的你把给在说为到从向往".contains($0)
            }
            guard (3...6).contains(suffix.count) else { continue }
            let parts = Set(HistoryQuery(String(suffix.reversed())).searchTerms)
            if parts.isSubset(of: names) { return parts }
        }
        return []
    }

    // A rename has two names, not a bag of interchangeable matching
    // words. Follow the old name backwards and the new name forwards.
    // A pronoun in place of the old name still requires real adjacency.
    private static func rename(_ line: String) -> (old: String?, new: String)? {
        guard let transition = line.firstMatch(of: /\b(?:rename(?:d)?|call it)\s+|\b(?:is|was)\s+(?:now\s+)?(?:called|known as)\s+|(?:改名|更名|改称)[为叫]?|(?:以后|现在)叫/) else { return nil }
        var old = String(line[..<transition.range.lowerBound])
        var new = String(line[transition.range.upperBound...])
        // In passive form the auxiliaries qualify the transition,
        // not the former name ("... has been renamed ...").
        old = old.replacing(/\s+(?:(?:has|have|had)\s+been|is|was|were|are)\s*$/, with: "")
        if transition.0.hasPrefix("call it") { old = "" }
        if transition.0.hasPrefix("rename") {
            new = new.replacing(/^(?:to|as)\s+/, with: "")
            if let split = new.firstMatch(of: /\s+(?:to|as)\s+/) {
                old = String(new[..<split.range.lowerBound])
                new = String(new[split.range.upperBound...])
            } else if let pronoun = new.firstMatch(of: /^(?:it|that|this)\s+/) {
                old = ""
                new = String(new[pronoun.range.upperBound...])
            }
        }
        old = old.replacing(/^(?:请)?(?:把|将|给)/, with: "").trimmingCharacters(in: .whitespaces)
        new = String(new.prefix { !"，,。.;；:：!！\n".contains($0) })
        let implicit = old.isEmpty || old.contains(/^(?:it|that|this)\b|^(?:它|这个|那个)/)
        return (implicit ? nil : old, new)
    }

    private static func references(_ name: String, in turns: [HomeHistoryTurn], range: Range<Int>) -> [Int] {
        let query = HistoryQuery(name)
        let terms = Set(query.searchTerms).union(query.identifiers).subtracting(generic).subtracting(fields)
        guard !terms.isEmpty else { return [] }
        return range.filter { index in
            var hits = [String]()
            _ = query.score(turns[index].statement, matches: &hits)
            return !turns[index].asksOnly && terms.isSubset(of: hits)
        }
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
    private let declarations: [Set<String>]
    private let dependencyText: [String?]
    private let fieldMatches: [Int]
    private let namedAntecedents: [Int: Int]
    private let relatedKeys: [Set<Int>]
    private let renames: [Set<Int>]
    private let unbound: Set<Int>

    /// Remove only an output convention in a complete formatting clause
    /// after the question. The same token in the subject or a lookup
    /// instruction remains mandatory. Excerpt admission uses the same keys.
    static func recordKeys(in text: String, query: HistoryQuery) -> Set<String> {
        let keys = query.identifiers
        guard !keys.isEmpty, let end = text.firstIndex(where: { $0 == "?" || $0 == "？" }) else { return keys }
        let tail = text[text.index(after: end)...].lowercased()
        let cleaned = tail.replacing(
            /(?:^|[.,;!?])\s*(?:please\s+)?(?:(?:reply|respond|return|write|give|use|print|answer|format|show|provide)(?:\s+(?:it|the\s+(?:time|answer|result)))?\s+)?(?:(?:with|in|using|as)\s+)?(?:the\s+|a\s+)?(?:(?:12|24)-hour\s+(?:time|clock|format|notation)|[1-9][0-9]?-(?:digit|decimal)\s+(?:number|format|notation))\s*(?=[.,;!?]|$)/,
            with: " ")
        guard cleaned != tail else { return keys }
        return keys.intersection(HistoryQuery(String(text[...end]) + " " + cleaned).identifiers)
    }

    init(_ question: String, users: [String], order: [Int], incomplete: Bool) {
        let turns = users.map(HomeHistoryTurn.init)
        self.users = turns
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
        let keys = Self.recordKeys(in: text, query: query)
        identifiers = keys
        let owner = Self.owner(text, names: names, fields: fields)
        qualification = owner
        let hits = users.map { turn -> Set<String> in
            var matches = [String]()
            _ = query.score(turn, matches: &matches)
            return Set(matches)
        }
        let anchors = names.union(keys)
        let subjects = hits.map { $0.intersection(anchors) }
        self.subjects = subjects
        let declarations = turns.indices.map { index -> Set<String> in
            guard turns[index].dense else { return subjects[index] }
            var words = [String]()
            _ = query.score(turns[index].statement, matches: &words)
            return anchors.intersection(words)
        }
        self.declarations = declarations
        dependencyText = turns.indices.map { index in
            let turn = turns[index]
            guard turn.dense, !subjects[index].isEmpty, !turn.asksOnly else {
                return turn.hasReference ? turn.statement : nil
            }
            // The short declaration list is useful for finding candidates,
            // but its row-count limit and delimiter filter cannot prove
            // absence of a dependency. Recheck rows naming this subject
            // for this test only. Never create a candidate or graph edge
            // merely because a repeated column contains a pronoun.
            let anchors = owner.isEmpty ? subjects[index] : owner
            let kept = Set(turn.statement.split(whereSeparator: \.isNewline))
            let original = users[index].lowercased()
            let selected = original.split(whereSeparator: \.isNewline).filter { row in
                if kept.contains(row) { return true }
                guard anchors.contains(where: { row.contains($0) }) else { return false }
                var hits = [String]()
                _ = query.score(String(row), matches: &hits)
                return anchors.isSubset(of: hits)
            }.joined(separator: "\n")
            return !HomeReplyHistory.freshTopic(selected) && selected.contains(HomeHistoryTurn.reference) ? selected : nil
        }
        // A change qualified by a fronted subject can refer back to the
        // same named record across unrelated turns. A trailing field or
        // a bare "make that ..." cannot bridge a gap this way.
        var owners: [Int: Int] = [:]
        for index in users.indices where turns[index].relative && index > 0 {
            let line = turns[index].statement
            guard let pivot = line.firstIndex(where: { ",，:：".contains($0) }) else { continue }
            let clause = String(line[..<pivot])
            guard clause.hasPrefix("for ") || clause.hasPrefix("regarding ") ||
                  line[pivot] == "：" || line[pivot] == ":" else { continue }
            let topic = subjects[index].intersection(HistoryQuery(clause).searchTerms)
            guard topic.count >= 2 || (!topic.isEmpty && topic == qualification) else { continue }
            let matches = (0..<index).filter { topic.isSubset(of: declarations[$0]) }
            if let exact = matches.last { owners[index] = exact }
        }
        namedAntecedents = owners

        var byKey = [String: [Int]]()
        var aliases = Array(repeating: Set<Int>(), count: users.count)
        var missing = Set<Int>()
        for index in turns.indices {
            let turn = turns[index]
            for key in turn.keys { byKey[key, default: []].append(index) }
            guard !turn.asksOnly, let names = Self.rename(turn.statement) else { continue }
            var links = Self.references(names.new, in: turns, range: (index + 1)..<turns.count)
            if let old = names.old {
                if let prior = Self.references(old, in: turns, range: 0..<index).last { links.append(prior) }
            } else if index > 0, order[index] - order[index - 1] == 1, !turns[index - 1].asksOnly {
                links.append(index - 1)
            } else {
                missing.insert(index)
            }
            for other in links {
                aliases[index].insert(other)
                aliases[other].insert(index)
            }
        }
        renames = aliases
        unbound = missing

        // Public model designations and shared row labels do not establish
        // identity between arbitrary materials. Directly requested IDs
        // remain searchable, including when repeated in many turns.
        var related = Array(repeating: Set<Int>(), count: users.count)
        for indices in byKey.values where indices.count >= 2 {
            guard indices.count == 2 || indices.dropFirst().allSatisfy({
                turns[$0].keys.count == 1 && turns[$0].continues
            }) else { continue }
            for index in indices.dropFirst() {
                related[indices[0]].insert(index)
                related[index].insert(indices[0])
            }
        }
        relatedKeys = related
        fieldMatches = hits.indices.filter { !hits[$0].isDisjoint(with: fields) }

        let earlier = HomeReplyHistory.dependsOnEarlierTurns(text)
        self.earlier = earlier
        let authored = text.contains(/\b(?:did i (?:just )?(?:say|tell|give|write|mention|provide|call|choose|pick|ask|assign)|i (?:said|gave|told|mentioned|wrote)|my (?:exact|original|earlier|first|previous))\b|我(?:的原话|说过|提过|之前|刚才|先前|上次|提到|给过)|原话/)
        let personal = text.contains(/\b(?:my|our|its|that|those|earlier|previous)\b|我|之前|先前|上次|那个|它的|前面|刚才/)
        recall = authored || (!fields.isEmpty && (personal ||
            (!users.isEmpty && (incomplete || earlier || text.contains(/\b(?:was|were)\b/)))))
    }

    mutating func required() -> Set<Int>? {
        guard !users.isEmpty else {
            return recall || HomeReplyHistory.requiresPriorEvenIfEmpty(text) || (incomplete && earlier) ? refuse(.missingContext) : []
        }
        if HomeReplyHistory.needsWholeThread(text) && incomplete { return refuse(.missingContext) }
        if text.contains(/\b(?:all previous (?:turns|messages|answers|replies)|everything above|entire conversation)\b|(?:所有|全部)(?:消息|对话|原文|前文|历史|内容|答复|回复)|(?:之前|以上)的?(?:所有|全部)/) {
            for index in users.indices { note(.wholeThread, index) }
            return Set(users.indices)
        }
        let recent = text.contains(/\b(?:previous|last) (?:answer|reply|response|message|question)\b|did i just say|上一(?:轮|条|句)|刚才那句/)
        let first = text.contains(/\bfirst (?:answer|question|message)\b|第一(?:轮|条|句)/)
        if recent && requestedFields.isEmpty && identifiers.isEmpty && names.isEmpty {
            note(.position, users.count - 1)
            return [users.count - 1]
        }
        var seeds = Set<Int>()
        if first { seeds.insert(0) }
        if recent { seeds.insert(users.count - 1) }
        for index in seeds.sorted() { note(.position, index) }
        if !identifiers.isEmpty {
            guard identifiers.isSubset(of: Set(subjects.joined())) else {
                // A direct record lookup may have no pronoun or past tense.
                // Unknown keys must not fall through to ordinary recency.
                let lookup = identifiers.contains { $0.contains(/^[a-z]+-?[0-9]+$/) } &&
                    users.contains { $0.dense || !$0.keys.isEmpty } &&
                    text.contains(/\b(?:how many|how much|which|where|when|look up|find|check|what (?:is|was|are|were|date|time|quantity))\b|多少|几[个号件份箱]|哪[一张个笔里条]|查询|查找|核对/)
                return recall || lookup || (incomplete && earlier) ? refuse(.missingIdentifier) : []
            }
            for key in identifiers.sorted() {
                let matches = users.indices.filter { subjects[$0].contains(key) }
                let named = matches.filter { !subjects[$0].isDisjoint(with: qualification) }
                for index in (named.isEmpty ? matches : named) {
                    note(.identifier, index)
                    seeds.insert(index)
                }
            }
        } else {
            let objects = objectMentions()
            for index in objects.sorted() { note(users[index].dense ? .sourceTable : .object, index) }
            seeds.formUnion(objects)
        }
        if seeds.isEmpty {
            if recall {
                guard names.isEmpty, fieldMatches.count == 1, !incomplete else { return refuse(.missingSubject) }
                note(.field, fieldMatches[0])
                seeds.insert(fieldMatches[0])
            } else {
                if incomplete && HomeReplyHistory.requiresPriorEvenIfEmpty(text) { return refuse(.missingContext) }
                guard earlier else { return [] }
                // Distinguish a comparison over the transcript from a
                // singular follow-up. "We" alone asks for neither.
                if text.contains(/\b(?:compare|both|those|these|them|everything)\b|比较|对比|这些|那些|两者/) {
                    seeds = Set(users.indices)
                } else if text.contains(/\b(?:it|that|same|continue|instead)\b|它|那个|继续|接着|照旧/) {
                    seeds.insert(users.count - 1)
                } else if text.contains(/\b(?:previous|earlier|before|decide\w*|agree\w*)\b|之前|先前|前面|上次|决定/) {
                    return refuse(.missingSubject)
                } else { return [] }
                for index in seeds.sorted() { note(.fallback, index) }
            }
        }
        // Strong qualifiers must be established by a single linked group,
        // even when several other records contain one of the same words.
        let scoped = (recall || earlier) && !qualification.isEmpty && !first && !recent
        var evidence = Set<Int>()
        for seed in seeds.sorted() {
            guard let group = linked(seed) else { return nil }
            if !scoped || confirmsOwner(group) { evidence.formUnion(group) }
            else { note(.unknownOwner, seed) }
        }
        guard !evidence.isEmpty else { return refuse(.unknownOwner) }
        if recall && !first && !recent && evidence.allSatisfy({ users[$0].asksOnly }) { return refuse(.unsupported) }
        return evidence
    }

    /// Give user statements priority over matching cells. A column
    /// repeated across every source cannot distinguish one record.
    private func objectMentions() -> Set<Int> {
        let matches = users.indices.filter { !subjects[$0].isEmpty }
        let named = matches.filter { !subjects[$0].isDisjoint(with: qualification) }
        let exact = named.filter { qualification.isSubset(of: declarations[$0]) && !users[$0].asksOnly }
        let candidates = exact.isEmpty ? (named.isEmpty ? matches : named) : exact
        let spoken = candidates.filter {
            !users[$0].asksOnly && (!users[$0].dense || users[$0].continues || exact.contains($0))
        }
        var pool = spoken.isEmpty ? candidates : spoken
        if pool.count >= 3 {
            let distinctive = Set(pool.flatMap { subjects[$0] }).filter { term in
                !pool.allSatisfy { subjects[$0].contains(term) }
            }
            if !distinctive.isEmpty {
                pool = pool.filter {
                    exact.contains($0) || !subjects[$0].isDisjoint(with: distinctive) || users[$0].continues || !renames[$0].isEmpty
                }
            } else if spoken.isEmpty && qualification.isEmpty {
                // A repeated heading across dense tables cannot establish
                // a named object. Do not select every row by a tie.
                return []
            }
        }
        let best = pool.map { subjects[$0].count }.max() ?? 0
        var selected = Set(pool.filter {
            subjects[$0].count == best || subjects[$0].count >= 2 || users[$0].material || users[$0].relative
        })
        if !spoken.isEmpty {
            // The only source table containing a term from the statement
            // may be the original on which an amendment depends.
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

    /// Keep the original text intact. Only the dependency check works at
    /// sentence granularity. Never let a later assertion discharge a
    /// reference in an earlier sentence or a separate condition.
    private func needsPredecessor(_ index: Int) -> Bool {
        guard let statement = dependencyText[index] else { return false }
        return !bindsWithinTurn(index, statement: statement)
    }

    private func bindsWithinTurn(_ index: Int, statement: String) -> Bool {
        guard !subjects[index].isEmpty else { return false }
        let query = HistoryQuery(text)
        let relevant = subjects[index].union(requestedFields).union(identifiers)
        func namesSubject(_ fragment: Substring) -> Bool {
            var hits = [String]()
            _ = query.score(String(fragment), matches: &hits)
            return qualification.isEmpty ? !subjects[index].isDisjoint(with: hits) : qualification.isSubset(of: hits)
        }

        // Keep the question boundary: an attached request for explanation
        // can refer to the statement immediately before it. A question
        // itself must never establish the subject of a later correction.
        let parts = statement.replacing(/[?？]/, with: "?\n")
            .replacing(/(?:[.!;]\s+|[。！；])/, with: "\n")
            .split(whereSeparator: \.isNewline)
        var previousNamed = false
        for (offset, part) in parts.enumerated() {
            let references = part.matches(of: HomeHistoryTurn.reference)
            let question = part.last == "?"
            var resolvedPossessive = false
            defer { previousNamed = !question && (resolvedPossessive || namesSubject(part)) }
            guard !references.isEmpty else { continue }
            if question, previousNamed,
               references.allSatisfy({ ["it", "its", "them", "this", "that", "these", "those", "它"].contains(String($0.output)) }),
               !part.contains(/\b(?:set|replace|change|instead|adopt|accept|withdraw\w*|cancel\w*|revoke\w*)\b|撤[回销]|采纳|改[成为]|换成|之前|原来/) {
                continue
            }
            guard !part.contains(/\b(?:if|unless|as before|unchanged|keep|retain|adopt|accept|withdraw\w*|revoke\w*|cancel\w*)\b|如果|若|除非|照旧|同前|不变|采纳|采用|撤[回销]|作废/) else { return false }

            // An unrelated independent observation can have a literal of
            // its own. Do not exempt edits, continuations or a second link.
            if references.count == 1, parts.count > 1,
               part.contains(/^\s*(?:(?:these|those|this|that)\s+\p{L}+\s+\p{L}+|(?:刚才|前面|上面)的\p{L}{2,}|[这那]一?[个条项组串]\p{L}{2,}|(?:please\s+)?(?:list|sort|show|print|summarize)\s+(?:these|those)\b)|(?:列出|排序|整理|总结)[^，。]{0,6}[这那][组项条]/),
               !HomeHistoryTurn(String(part)).continues {
                var hits = [String]()
                _ = query.score(String(part), matches: &hits)
                if relevant.isDisjoint(with: hits) { continue }
            }
            for link in references {
                let prefix = part[..<link.range.lowerBound]
                let rest = part[link.range.upperBound...]
                let tail = rest.prefix { !",，".contains($0) }
                // A relative clause modifies the immediately preceding
                // noun. A report can instead put the named subject after
                // the verb. Neither form establishes an omitted old value.
                if link.output == "that", Self.assertion(in: tail) != nil {
                    let noun = prefix.trimmingCharacters(in: .whitespaces)
                    if namesSubject(prefix), subjects[index].contains(where: { noun.hasSuffix($0) }) { continue }
                    if prefix.contains(/^\s*(?:i|we)\s+[\p{L}'-]+\s+$/), namesSubject(tail) { continue }
                }
                if link.output == "刚才", prefix.hasSuffix("我"), Self.assertion(in: rest) != nil,
                   namesSubject(prefix) || namesSubject(rest) { continue }
                if link.output.hasPrefix("这"), prefix.hasSuffix("，"), namesSubject(prefix),
                   let field = Self.assertion(in: tail), requestedFields.contains(where: { field.contains($0) }) {
                    continue
                }
                switch link.output {
                case "it", "its", "它":
                    // A possessive needs a named subject in the current
                    // clause or the immediately preceding declaration.
                    let trimmed = prefix.trimmingCharacters(in: .whitespaces)
                    guard (trimmed.isEmpty ? previousNamed : namesSubject(prefix)) else { return false }
                    if link.output == "its", prefix.contains(/\b(?:in|on|by|at|with)\s+$/),
                       offset + 1 < parts.count, Self.assignsField(String(parts[offset + 1])) { continue }
                    guard trimmed.isEmpty || trimmed.contains(/(?:[,:，：]|\band)$/),
                          Self.assertion(in: tail) != nil else { return false }
                    // A verified possessive assignment is still about its
                    // antecedent. An intervening unrelated sentence clears it.
                    if trimmed.isEmpty { resolvedPossessive = true }
                case "this", "that", "these", "those", "previous", "earlier", "prior", "刚才":
                    guard let owner = Self.assertion(in: tail), namesSubject(owner) else { return false }
                default:
                    guard link.output.hasPrefix("这") || link.output.hasPrefix("那"),
                          let owner = Self.assertion(in: tail), namesSubject(owner) else { return false }
                }
            }
        }
        return true
    }

    /// Return only the noun phrase before an assignment or an explicit
    /// state. A number in a negation or a later clause is not a value.
    private static func assertion(in clause: Substring) -> Substring? {
        guard let predicate = clause.matches(of: /\b(?:is|are|was|were|has|have|reads?|costs?|holds?|equals?)\b|(?:\bat\b|在)(?=\s*\d)|[:：=为是叫]|(?:尚未|还未|还没有|尚无|未)(?=\p{L})/).first(where: {
            // A clock or ratio alone is not a field assignment.
            !(($0.output == ":" || $0.output == "：") && clause[..<$0.range.lowerBound].last?.isNumber == true)
        }) else { return nil }
        let value = clause[predicate.range.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, !value.contains(/^(?:not\s+\d|不[是为]|(?:the\s+)?(?:same|former|latter)\b)/) else { return nil }
        return clause[..<predicate.range.lowerBound]
    }

    /// Each edge has to be established independently. Shared identifiers
    /// and explicit renames allow remote links. Pronouns require adjacency
    /// in the original transcript, not in a packed array.
    private mutating func linked(_ seed: Int) -> Set<Int>? {
        var group: Set<Int> = [seed]
        for _ in users.indices {
            let before = group
            for index in group.sorted() {
                if unbound.contains(index) { return refuse(.missingPredecessor, index) }
                for next in relatedKeys[index].sorted() where group.insert(next).inserted {
                    note(.sharedIdentifier, next, related: index)
                }
                for next in renames[index].sorted() where group.insert(next).inserted {
                    note(.rename, next, related: index)
                }
            }
            for index in users.indices {
                if relatedKeys[index].contains(where: { $0 < index }) ||
                    renames[index].contains(where: { $0 < index }) { continue }
                if let original = namedAntecedents[index] {
                    if group.contains(original), group.insert(index).inserted {
                        note(.namedAntecedent, index, related: original)
                    }
                    if group.contains(index), group.insert(original).inserted {
                        note(.namedAntecedent, original, related: index)
                    }
                    continue
                }
                let turn = users[index]
                // A follow-up can repeat an attribute of the prior
                // subject while leaving out its name. Only a bound
                // reference may do so, and only across real adjacency.
                let attribute = turn.relative && turn.continues && !turn.dense &&
                    !qualification.isEmpty && subjects[index].isDisjoint(with: qualification)
                let follows = (subjects[index].isEmpty || attribute) &&
                    (turn.continues || unbound.contains(index)) && order[index] > 0
                if follows && group.contains(index - 1), group.insert(index).inserted {
                    note(.continuation, index, related: index - 1)
                }
                guard group.contains(index), follows || needsPredecessor(index) else { continue }
                guard index > 0, order[index] - order[index - 1] == 1,
                      !recall || !users[index - 1].asksOnly else { return refuse(.missingPredecessor, index) }
                if group.insert(index - 1).inserted { note(.predecessor, index - 1, related: index) }
            }
            if before == group { break }
        }
        return group
    }
}
