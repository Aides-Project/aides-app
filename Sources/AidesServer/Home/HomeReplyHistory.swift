import AidesCore
import AidesExecution
import Foundation

/// Decide what can be sacrificed before dispatch. A reference to earlier
/// context is conservative. It cannot make a workspace source optional.
enum HomeReplyHistory {
    /// A user may explicitly set an old subject aside in a separate
    /// clause. Exclude that clause from the next subject, not from the
    /// recorded user question. An instruction to skip one filter inside
    /// a search does not constitute a topic change.
    static func afterTopicBoundary(_ question: String) -> String? {
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let split = text.firstIndex(where: { "，,。.;；:：\n".contains($0) }) else { return nil }
        let first = text[..<split].lowercased()
        guard first.wholeMatch(of: /(?:先)?(?:不用|不看|不接着|不讨论|不提|放下|撇开)(?:刚才|上面|之前|前面|原来|上次)的?(?:任务|清单|话题|问题|内容|对话)|(?:set aside|leave aside|forget) (?:the )?(?:last|previous|earlier) (?:topic|question|tasks?|list)/) != nil else { return nil }
        let next = text[text.index(after: split)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return next.isEmpty ? nil : next
    }

    static func freshTopic(_ question: String) -> Bool {
        let line = question.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["new topic", "new question", "unrelated question", "change of subject",
                "换个话题", "另一个问题", "新问题", "不接着上面", "换个问题"].contains(where: line.hasPrefix) ||
            afterTopicBoundary(question) != nil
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
        "remind", "exactly", "just", "wrote", "write", "told", "called", "provided", "assigned", "assign",
        "our", "were", "has", "had", "where", "when", "how", "one", "same", "first", "previously",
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
    private static func assignsField(_ line: String) -> Bool {
        let body = line.replacing(/^\s*(?:the\s+)?/, with: "")
        return fields.contains { field in
            guard body.hasPrefix(field) else { return false }
            return String(body.dropFirst(field.count)).contains(/^\s*(?:[:=：为是]|is\b|was\b|reads\b)/)
        }
    }

    private static func isEdit(_ line: String) -> Bool {
        line.contains(/\b(?:correction|actually|instead|replace|changed?|wrong|withdraw|cancel|not|no longer)\b|更正|改为|改成|换成|不是|不对|不要|撤回|作废|有误|说错/)
    }

    private static func pointsBack(_ line: String) -> Bool {
        line.contains(/\b(?:it|its|those|these|same|above|former|latter|previous|earlier)\b|它|[这那](?:一)?[个条项组串]|上述|前面|刚才|上面|上一|沿用|其余|其他条件/) ||
            line.contains(/\b(?:that|this)\b(?!\s+(?:is|was|the|my|our|a|an)\b)/)
    }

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
        let named = subjectTerms(text, terms: terms)
        let anchors = named.union(query.identifiers)
        let subjects = hits.map { $0.intersection(anchors) }
        let recent = text.contains(/\b(?:previous|last) (?:answer|reply|response|message|question)\b|did i just say|上一(?:轮|条|句)|刚才那句/)
        let first = text.contains(/\bfirst (?:answer|question|message)\b|第一(?:轮|条|句)/)
        // A request for the last utterance can quote that turn itself.
        // It is not a request to apply a relative edit to another object.
        if recent && authored && !field && !query.hasIdentifier && named.isEmpty {
            return [users.count - 1]
        }
        let strength = subjects.map(\.count).max() ?? 0
        let partial = recall && field && !first && !recent && strength < named.count && !query.hasIdentifier
        let multiple = partial && text.contains(/\b(?:and|both|compare)\b|和|以及|对比|、/)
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
            required.formUnion(users.indices.filter { multiple ? !subjects[$0].isEmpty : subjects[$0].count == strength })
        }
        if required.isEmpty {
            if recall {
                let candidates = users.indices.filter { !hits[$0].isDisjoint(with: fields) }
                guard named.isEmpty, candidates.count == 1, !incomplete else { return nil }
                required.insert(candidates[0])
            } else {
                if incomplete && requiresPriorEvenIfEmpty(text) { return nil }
                guard earlier else { return [] }
                required = Set(users.indices)
            }
        }
        func asksOnly(_ index: Int) -> Bool {
            let line = users[index].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return line.contains(/^(?:what|which|when|where|whose|how|can you|could you)\b[^.?!]*\?$/) ||
                line.contains(/^[^。！？]+(?:多少|什么|哪[个里天])[^。！？]*[?？]$/)
        }
        // Adjacency belongs to the authorized transcript, not the packed
        // array. A missing predecessor can never be replaced by an older pair.
        let keys = users.map { HistoryQuery($0).identifiers }
        var predecessor = Set<Int>()
        var continuation = Set<Int>()
        for index in users.indices {
            let line = users[index].lowercased()
            guard !freshTopic(line) else { continue }
            let edit = isEdit(line), relative = pointsBack(line)
            let implicit = subjects[index].isEmpty
            if !implicit && (edit || relative) { required.insert(index) }
            let repeatsKey = !keys[index].isEmpty && users.indices.prefix(index).contains {
                !keys[$0].isDisjoint(with: keys[index])
            }
            let follows = implicit && !repeatsKey && (edit || assignsField(line) ||
                line.contains(/^\s*(?:它|这个|那个|其余|其他条件|\b(?:it|its|that|same)\b)/))
            // A complete opening statement can introduce its own referent.
            // A retained turn at a later position cannot claim that exception.
            if relative && !repeatsKey && (order[index] > 0 || keys[index].isEmpty) {
                predecessor.insert(index)
            }
            if follows && order[index] > 0 {
                guard index > 0, order[index] - order[index - 1] == 1 else { return nil }
                predecessor.insert(index)
                continuation.insert(index)
            }
        }
        // At most six authorized user turns. Follow a repeated identifier
        // across gaps, but bind a relative phrase only to its actual parent.
        // A later turn may be the first one to give an earlier value a name.
        func linked(_ seeds: Set<Int>) -> Set<Int>? {
            var group = seeds
            for _ in users.indices {
                let before = group
                let identifiers = Set(group.flatMap { keys[$0] })
                group.formUnion(users.indices.filter { !keys[$0].isDisjoint(with: identifiers) })
                for index in predecessor.intersection(group) {
                    guard index > 0, order[index] - order[index - 1] == 1 else { return nil }
                    if recall && asksOnly(index - 1) { return nil }
                    group.insert(index - 1)
                }
                for index in continuation where group.contains(index - 1) { group.insert(index) }
                if group == before { break }
            }
            return group
        }
        // Qualifiers may span a linked pair. Two unrelated records must
        // never supply half of a single object's name each.
        func coversName(_ group: Set<Int>) -> Bool {
            let found = Set(group.flatMap { subjects[$0] })
            let characters = Set<Character>(found.joined())
            return named.subtracting(found).allSatisfy { term in
                // A bigram across a boundary between two named Han
                // attributes need not occur as one contiguous token.
                term.unicodeScalars.allSatisfy { $0.properties.isIdeographic } && term.allSatisfy(characters.contains)
            }
        }
        if partial && !multiple {
            let groups = required.compactMap { linked([$0]) }.filter(coversName)
            guard !groups.isEmpty else { return nil }
            required = Set(groups.joined())
        } else {
            guard let group = linked(required), !partial || coversName(group) else { return nil }
            required = group
        }
        // Questions which merely ask for the field cannot establish an
        // answer supplied exclusively by the assistant.
        if recall && !first && !recent && required.allSatisfy(asksOnly) { return nil }
        return required
    }

    /// Leave compact context in place for the real tokenizer's next fit.
    /// Pair size orders optional removals only. It never decides evidence,
    /// clips a message, or overrides the host's required source IDs.
    static func reducing(_ current: ModelContext, requiredPairs: Int) throws -> ModelContext {
        guard current.history.count > requiredPairs * 2 else { throw ModelExecutionError.inputLimit }
        guard requiredPairs > 0 else { return try droppingOldest(current) }
        var minimum = current
        while minimum.history.count > requiredPairs * 2 {
            minimum = try droppingOldest(minimum)
        }
        let pinned = Set(minimum.history.compactMap(\.sourceMessageID))
        guard pinned.count == requiredPairs else { throw ModelExecutionError.inputLimit }
        var remove = Set<UUID>()
        var oldest: UUID?
        for index in stride(from: 0, to: current.history.count, by: 2) {
            let user = current.history[index], reply = current.history[index + 1]
            guard let id = user.sourceMessageID, !pinned.contains(id) else { continue }
            if oldest == nil { oldest = id }
            if user.text.utf8.count + reply.text.utf8.count > 2_048 { remove.insert(id) }
        }
        if remove.isEmpty, let oldest { remove.insert(oldest) }
        // An optional orphan can otherwise look like a correction to a
        // different, newly adjacent record in the sparse prompt.
        for index in stride(from: 2, to: current.history.count, by: 2) {
            guard let prior = current.history[index - 2].sourceMessageID, remove.contains(prior),
                  let id = current.history[index].sourceMessageID, !pinned.contains(id) else { continue }
            let line = current.history[index].text.lowercased()
            if pointsBack(line) || isEdit(line) || assignsField(line) { remove.insert(id) }
        }
        guard !remove.isEmpty else { throw ModelExecutionError.inputLimit }
        var reduced = current.prioritizing(citations: [], messages: pinned, lowerPriority: remove)
        for _ in remove { reduced = try droppingOldest(reduced) }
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
