import AidesCore
import AidesExecution
import Foundation

/// Decide what can be sacrificed before dispatch. A reference to earlier
/// context is conservative. It cannot make a workspace source optional.
enum HomeReplyHistory {
    static func freshTopic(_ question: String) -> Bool {
        let line = question.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["new topic", "new question", "unrelated question", "change of subject",
                "换个话题", "另一个问题", "新问题", "不接着上面", "换个问题"].contains(where: line.hasPrefix)
    }

    static func needsWholeThread(_ question: String) -> Bool {
        let line = question.lowercased()
        return ["first answer", "first question", "first message", "beginning", "original request", "all previous", "everything above", "earliest",
                "最初", "最早", "第一", "开头", "全部", "所有"].contains(where: line.contains)
    }

    /// When a private thread disappears (for example, after withdrawal),
    /// an explicit reference to it cannot become a free-standing prompt.
    static func requiresPriorEvenIfEmpty(_ question: String) -> Bool {
        if freshTopic(question) { return false }
        let text = question.lowercased()
        return ["刚才", "先前那", "上一轮", "上一条", "上次说", "你说过", "你刚说", "之前那", "上面的",
                "previous answer", "previous reply", "earlier answer", "earlier reply", "you said", "you say before",
                "your last response", "last message", "our last conversation"].contains(where: text.contains)
    }

    static func dependsOnEarlierTurns(_ question: String) -> Bool {
        if freshTopic(question) { return false }
        if needsWholeThread(question) { return true }
        let line = question.lowercased()
        if ["之前", "刚才", "前面", "先前", "上面", "上述", "上次", "上一", "上回", "最初", "第一",
            "原来", "前者", "后者", "接着", "继续", "照旧", "沿用", "那个", "它", "这些", "那些",
            "该项", "前几", "更正", "其他条件不变", "呢"].contains(where: line.contains) { return true }
        let words = line.split { !$0.isLetter }
        return !Set(words).isDisjoint(with: ["earlier", "previous", "previously", "above", "before", "first",
            "former", "latter", "those", "these", "them", "it", "that", "same", "again", "instead", "original",
            "continue", "correction", "last", "prior", "then", "revisit", "still", "we"])
    }

    /// Only user turns can identify an object or establish a correction.
    /// Field words shared by unrelated records do not identify their owner.
    private static let generic: Set<String> = [
        "did", "you", "tell", "said", "say", "give", "gave", "mentioned", "mention", "please", "recall",
        "remember", "previous", "earlier", "before", "about", "original", "exact", "wording", "again",
        "its", "now", "current", "latest", "final", "use", "can", "only", "answer", "return", "should",
        "remind", "exactly", "just", "wrote", "write", "told", "called", "provided",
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

    /// nil requires clarification. An empty set permits ordinary recency
    /// trimming. Otherwise preserve the entire group, in transcript order.
    static func required(_ question: String, users: [String], positions: [Int]? = nil, incomplete: Bool = false) -> Set<Int>? {
        if freshTopic(question) { return [] }
        let order = positions ?? Array(users.indices)
        guard order.count == users.count, order.allSatisfy({ $0 >= 0 }), order == Set(order).sorted() else { return nil }
        let incomplete = incomplete || order != Array(users.indices)
        let text = question.lowercased()
        let authored = text.contains(/\b(?:did i (?:just )?(?:say|tell|give|write|mention|provide|call|choose|pick|ask|assign)|i (?:said|gave|told|mentioned|wrote)|my (?:exact|original|earlier|first|previous))\b|我(?:的原话|说过|提过|之前|刚才|先前|上次|提到|给过)|原话/)
        let earlier = dependsOnEarlierTurns(text)
        let whole = needsWholeThread(text)
        let query = HistoryQuery(text)
        var terms = [String]()
        _ = query.score(text, matches: &terms)
        let field = !fields.isDisjoint(with: terms)
        // A date, an ordinal or past tense alone does not make an
        // independent question a request for private conversation history.
        let personal = text.contains(/\b(?:my|our|its|that|those|earlier|previous)\b|我|之前|先前|上次|那个|它的|前面|刚才/)
        let recall = authored || (field && (personal ||
            (!users.isEmpty && (incomplete || earlier || text.contains(/\b(?:was|were)\b/)))))
        guard !users.isEmpty else {
            return recall || requiresPriorEvenIfEmpty(text) || (incomplete && earlier) ? nil : []
        }
        if whole && incomplete { return nil }
        if text.contains(/\b(?:all previous|everything above|entire conversation)\b|所有|全部/) {
            return Set(users.indices)
        }
        let hits = users.map { turn -> Set<String> in
            var terms = [String]()
            _ = query.score(turn, matches: &terms)
            return Set(terms).subtracting(generic)
        }
        let subjects = hits.map { matches in
            matches.subtracting(fields).filter { word in
                !word.contains(where: { "我你的是什么多少吗呢".contains($0) })
            }
        }
        let recent = text.contains(/\b(?:previous|last) (?:answer|reply|response|message|question)\b|did i just say|上一(?:轮|条|句)|刚才那句/)
        let first = text.contains(/\bfirst (?:answer|question|message)\b|第一(?:轮|条|句)/)
        // A request for the last utterance can quote that turn itself.
        // It is not a request to apply a relative edit to another object.
        let named = Set(query.searchTerms).subtracting(fields).subtracting(generic)
        if recent && authored && !field && !query.hasIdentifier && named.isEmpty {
            return [users.count - 1]
        }
        let strength = subjects.map(\.count).max() ?? 0
        var required = Set<Int>()
        if first { required.insert(0) }
        if recent { required.insert(users.count - 1) }
        if query.hasIdentifier {
            let found = subjects.reduce(into: Set<String>()) { $0.formUnion($1) }
            if !query.identifiers.isSubset(of: found) {
                return recall || (incomplete && earlier) ? nil : []
            }
            required.formUnion(users.indices.filter { !subjects[$0].isDisjoint(with: query.identifiers) })
        } else if strength > 0 {
            required.formUnion(users.indices.filter { subjects[$0].count == strength })
        }
        if required.isEmpty {
            if recall {
                let candidates = users.indices.filter { !hits[$0].isDisjoint(with: fields) }
                let subject = Set(query.searchTerms).subtracting(fields).subtracting(generic)
                guard subject.isEmpty, candidates.count == 1, !incomplete else { return nil }
                required.insert(candidates[0])
            } else {
                if incomplete && requiresPriorEvenIfEmpty(text) { return nil }
                guard earlier else { return [] }
                required = Set(users.indices)
            }
        }
        // Adjacency belongs to the authorized transcript, not the packed
        // array. A missing predecessor can never be replaced by an older pair.
        var dependent = [Int]()
        for index in users.indices {
            let line = users[index].lowercased()
            guard !freshTopic(line) else { continue }
            let edit = line.contains(/\b(?:correction|actually|instead|replace|changed?|wrong|withdraw|cancel|not|no longer)\b|更正|改为|改成|换成|不是|不对|不要|撤回|作废|有误|说错/)
            let relative = line.contains(/^\s*(?:它|这个|那个|其余|其他条件|\b(?:it|its|that|same)\b)/)
            guard edit || relative else { continue }
            let reference = HistoryQuery(line)
            let repeatsValue = reference.hasIdentifier && required.contains { earlier in
                earlier < index && reference.identifierSupport(in: users[earlier]) != nil
            }
            if !subjects[index].isEmpty || repeatsValue {
                required.insert(index)
            } else if order[index] > 0 {
                guard index > 0, order[index] - order[index - 1] == 1 else { return nil }
                dependent.append(index)
                if required.contains(index - 1) { required.insert(index) }
            }
        }
        // A reduction in this very request cannot detach a kept follow-up.
        for index in dependent.reversed() where required.contains(index) { required.insert(index - 1) }
        // Questions which merely ask for the field cannot establish an
        // answer supplied exclusively by the assistant.
        if recall && !first && !recent && required.allSatisfy({ index in
            let line = users[index].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return line.contains(/^(?:what|which|when|where|whose|how|can you|could you)\b[^.?!]*\?$/) ||
                line.contains(/^[^。！？]+(?:多少|什么|哪[个里天])[^。！？]*[?？]$/)
        }) { return nil }
        return required
    }

    /// On overflow drop the unrelated pairs together. An independent turn
    /// still evicts one old pair at a time, keeping as much recency as fits.
    static func reducing(_ current: ModelContext, requiredPairs: Int) throws -> ModelContext {
        guard current.history.count > requiredPairs * 2 else { throw ModelExecutionError.inputLimit }
        var reduced = try droppingOldest(current)
        while requiredPairs > 0 && reduced.history.count > requiredPairs * 2 {
            reduced = try droppingOldest(reduced)
        }
        return reduced
    }

    /// Home supplies complete user and assistant pairs. Guard both shape and
    /// source equality so no other optional-content policy can drop a record.
    static func droppingOldest(_ current: ModelContext) throws -> ModelContext {
        guard current.history.count >= 2, current.history[0].role == .user,
              current.history[1].role == .assistant,
              let reduced = current.discardingOldestOptionalContent(),
              reduced.history.count == current.history.count - 2,
              reduced.blocks.map(\.citation) == current.blocks.map(\.citation) else {
            throw ModelExecutionError.inputLimit
        }
        return reduced
    }
}
