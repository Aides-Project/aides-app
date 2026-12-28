import AidesCore
import Foundation

extension HistoryQuery {
    func strongTopic<S: Sequence>(in hits: S) -> Bool where S.Element == String {
        let topic = Set(searchTerms).intersection(hits)
        guard identifiers.isSubset(of: topic) else { return false }
        return topic.count >= 3 || topic.lazy.filter { $0.count >= 4 }.prefix(2).count == 2
    }
}

extension TaskContext {
    // A short leading question can be just an introduction. A second
    // question may carry the actual subject. Instructions following the
    // last question mark cannot provide it.
    static func recentSubject(_ question: String) -> HistoryQuery {
        let marks = "？?"
        let first = question.prefix { !marks.contains($0) }
        let topic = HistoryQuery(String(first))
        guard let end = question.lastIndex(where: { marks.contains($0) }),
              first.endIndex < end, !topic.hasIdentifier else { return topic }
        let next = HistoryQuery(String(question[question.index(after: first.endIndex)..<end]))
        if topic.searchTerms.count <= 3 { return next.searchTerms.count > topic.searchTerms.count ? next : topic }
        // Do not discard a potentially meaningful opening clause. A short
        // lead-in can itself have four terms even without naming a topic.
        if first.utf8.count <= 40, !next.hasIdentifier, next.searchTerms.count >= 2 * topic.searchTerms.count {
            return HistoryQuery(String(first) + " " + String(question[question.index(after: first.endIndex)..<end]))
        }
        return topic
    }

    /// A strong topic hit can be the start of an exchange, with the
    /// concrete detail and its correction in the next short replies. Only
    /// affect deletion order for ordinary pairs already in this request.
    static func retainRecentThread(_ question: String, in history: ChatHistory,
                                   recent: Set<UUID>, selected: inout Set<UUID>) {
        guard selected.count <= 2, recent.count > 8, question.utf8.count <= 512,
              !historical(question), !continues(question), !startsScope(question), !hasChoice(question) else { return }
        // A request can name its topic before the first comma without
        // containing a question. Require a unique, literal topic in an
        // already retained user message. Do not search other conversations.
        if selected.isEmpty {
            guard let end = question.firstIndex(where: { "，,:：".contains($0) }),
                  !question.contains(where: { "?？".contains($0) }) else { return }
            let title = question[..<end].trimmingCharacters(in: .whitespaces)
            guard (5...64).contains(title.count), HistoryQuery(title).searchTerms.count >= 3 else { return }
            let hits = history.recent.lazy.filter {
                $0.role == .user && recent.contains($0.id) && $0.text.utf8.count <= 512 && $0.text.contains(title)
            }.prefix(2)
            guard hits.count == 1, let hit = hits.first, RecallPolicy.direct(hit.text) == hit.text else { return }
            selected.insert(hit.id)
        }
        let subject = recentSubject(question)
        guard subject.identifiers.count <= 1, subject.searchTerms.count >= 2 else { return }
        if let thread = linkedThread(subject, in: history, recent: recent, selected: selected, earlier: false) {
            selected = Set(thread.map { $0[0].id })
        } else if selected.count == 1, let id = selected.first,
                  let pair = qualification(after: id, subject: subject, in: history, recent: recent) {
            selected.formUnion(pair)
        } else if selected.count == 2 {
            // Two independent matches need not themselves be adjacent.
            // Complete the newer one if both still fit the same reserve.
            let slots = selected.compactMap { history.localPairs[$0]?.slot }.sorted()
            let turns = history.taskTurns
            guard slots.count == 2, slots.allSatisfy(turns.indices.contains) else { return }
            if let missing = priorToEdit(subject, in: history, recent: recent, slots: slots) {
                selected.insert(missing)
                return
            }
            if let middle = sharedDetail(subject, in: history, recent: recent, from: slots[0], to: slots[1]) {
                selected.insert(middle)
                return
            }
            guard slots[0] + 1 < slots[1],
                  let tail = linkedThread(subject, in: history, recent: recent,
                                          selected: [turns[slots[1]][0].id], earlier: false),
                  tail.startIndex == slots[1] else { return }
            let bytes = (turns[slots[0]] + tail.flatMap { $0 }).reduce(0) { $0 + $1.text.utf8.count }
            if bytes <= budget { selected.formUnion(tail.map { $0[0].id }) }
        }
    }

    private static func stems(_ line: String) -> Set<String> {
        Set(HistoryQuery(line).searchTerms.compactMap { word in
            let stem = word.replacing(/(?:ing|ed|s)$/, with: "")
            return stem.count >= 4 ? stem : nil
        })
    }

    // A single-field retraction may start a segment just because the verb
    // comes first. Within the already authorized local suffix, identify the
    // two prerequisites of that exact retraction. Never reopen the segment.
    static func scopedWithdrawal(_ question: String, boundary: Int,
                                 in history: ChatHistory, recent: Set<UUID>) -> Set<UUID> {
        let turns = history.taskTurns
        guard !history.previousUnavailable, question.utf8.count <= 512,
              let last = turns.firstIndex(where: { history.order[$0[0].id] == boundary }),
              last >= turns.startIndex + 2 else { return [] }
        let text = turns[last][0].text
        guard text.utf8.count <= 240,
              text.wholeMatch(of: /(?:请?撤回[\p{L}\d -]{2,48}的(?:更正|修改|例外)|revoke the (?:change|exception) for [\p{L}\d -]{3,80})[.。]?/.ignoresCase()) != nil,
              !text.contains(/任务|所有|全部|清除|忘记|话题|如果|假设|\b(?:all|everything|task|if|unless|and|or)\b/.ignoresCase()) else { return [] }
        let query = recentSubject(question)
        guard query.identifiers.count == 1 else { return [] }
        let previous = turns[..<last].suffix(8)
        let roots = previous.indices.filter { i in
            let user = turns[i][0]
            return user.text.utf8.count <= 512 && query.identifierSupport(in: user.text) != nil
        }
        guard roots.count == 1, let first = roots.first, !startsScope(turns[first][0].text),
              let middle = sharedDetail(query, in: history, recent: recent, from: first, to: last,
                                        scopedRetraction: true) else { return [] }
        return [turns[first][0].id, middle, turns[last][0].id]
    }

    /// Two already selected originals can straddle a condition. Give its
    /// pair the same fitting priority only when it repeats both the subject
    /// and a distinct detail of the later statement. Never infer its effect.
    private static func sharedDetail(_ query: HistoryQuery, in history: ChatHistory,
                                     recent: Set<UUID>, from first: Int, to last: Int,
                                     scopedRetraction: Bool = false) -> UUID? {
        let turns = history.taskTurns
        guard (2...8).contains(last - first), !history.previousUnavailable else { return nil }
        func original(_ i: Int) -> Message? {
            let user = turns[i][0], answer = turns[i][1]
            guard recent.contains(user.id), recent.contains(answer.id),
                  let grant = history.localPairs[user.id], grant.reply == answer.id, !grant.derived,
                  grant.updatedUserText == nil, grant.updatedAssistantText == nil,
                  !history.restrictedIDs.contains(answer.id), !history.restrictedIDs.contains(user.id),
                  user.text.utf8.count <= 512, answer.text.utf8.count <= 768,
                  !user.text.contains(/[?？]/), RecallPolicy.direct(user.text) == user.text else { return nil }
            return user
        }
        guard let start = original(first), let end = original(last) else { return nil }
        let root = HistoryQuery(start.text), later = HistoryQuery(end.text)
        guard root.identifiers == query.identifiers, later.identifiers.isSubset(of: root.identifiers) else { return nil }
        let topic = Set(query.searchTerms).intersection(root.searchTerms).intersection(later.searchTerms)
            .subtracting(query.identifiers)
        guard topic.count >= 3 || topic.filter({ $0.count >= 4 }).count >= 2 else { return nil }
        let details = Set(later.searchTerms).subtracting(root.searchTerms).subtracting(query.searchTerms)
        let links = stems(end.text).subtracting(stems(start.text))
        var match: Int?
        for i in (first + 1)...last {
            let user = turns[i][0]
            guard let previous = history.order[turns[i - 1][1].id],
                  history.order[user.id] == previous + 1,
                  (scopedRetraction && i == last) || !startsScope(user.text) else { return nil }
            guard i < last, original(i) != nil else { continue }
            let words = HistoryQuery(user.text)
            guard words.identifiers.isSubset(of: root.identifiers), topic.isSubset(of: words.searchTerms),
                  details.intersection(words.searchTerms).count >= 2 ||
                    !links.isDisjoint(with: stems(user.text)) else { continue }
            guard match == nil else { return nil }
            match = i
        }
        guard let match else { return nil }
        let bytes = [first, match, last].flatMap { turns[$0] }.reduce(0) { $0 + $1.text.utf8.count }
        return bytes <= budget ? turns[match][0].id : nil
    }

    /// A matching assistant claim cannot stand in for the user's later
    /// conditions. Protect a short exchange only if the users name the same
    /// subject and the qualification repeats an independent detail of both.
    private static func qualification(after id: UUID, subject: HistoryQuery,
                                      in history: ChatHistory, recent: Set<UUID>) -> Set<UUID>? {
        let turns = history.taskTurns
        guard !subject.hasIdentifier, !history.previousUnavailable,
              let start = history.localPairs[id]?.slot, turns.indices.contains(start),
              start + 2 < turns.endIndex else { return nil }
        func original(_ index: Int) -> Message? {
            let pair = turns[index]
            guard recent.contains(pair[0].id), recent.contains(pair[1].id),
                  let user = history.original(forSelectedReply: pair[1].id), user.id == pair[0].id,
                  !user.text.contains(/[?？]/), RecallPolicy.direct(user.text) == user.text else { return nil }
            return user
        }
        guard let first = original(start), first.id == id else { return nil }
        let source = HistoryQuery(first.text)
        let theme = Set(subject.searchTerms).intersection(source.searchTerms)
        guard subject.strongTopic(in: theme), !source.hasIdentifier else { return nil }
        let details = Set(source.searchTerms).subtracting(theme)
        // Allow a brief aside without retaining it. Do not traverse a
        // missing grant or skip a more recent statement on the subject.
        let span = turns[(start + 1)...].suffix(nearbyTurns)
        for i in span.indices.reversed() {
            let pair = turns[i]
            guard let user = history.original(forSelectedReply: pair[1].id) else { return nil }
            var hits = [String]()
            _ = subject.score(user.text, matches: &hits)
            guard subject.strongTopic(in: theme.intersection(hits)) else { continue }
            guard span.indices.contains(i + 1), original(i) != nil, let next = original(i + 1),
                  adjacentResponse(pair[1], reply: next),
                  let position = history.order[pair[1].id], history.order[next.id] == position + 1 else { return nil }
            let middle = HistoryQuery(user.text), end = HistoryQuery(next.text)
            let repeated = details.intersection(end.searchTerms)
            guard !middle.hasIdentifier, !end.hasIdentifier, repeated.count >= 2,
                  repeated.intersection(middle.searchTerms).contains(where: {
                      $0.count >= 4 || $0.unicodeScalars.first?.properties.isIdeographic == true
                  }) else { return nil }
            let bytes = [start, i, i + 1].flatMap { turns[$0] }.reduce(0) { $0 + $1.text.utf8.count }
            return bytes <= budget ? [user.id, next.id] : nil
        }
        return nil
    }

    /// For an explicit field-only retraction, preserve the original when
    /// it is unique in the already admitted suffix. Never infer the result.
    private static func priorToEdit(_ subject: HistoryQuery, in history: ChatHistory,
                                    recent: Set<UUID>, slots: [Int]) -> UUID? {
        let turns = history.taskTurns, edit = slots[0], last = slots[1]
        let undo = turns[last][0].text
        guard last == edit + 1, !subject.hasIdentifier, history.currentTopic(follows: last),
              revisitsEdit(turns[edit][0].text, undo), undo.contains(/仍|保留|不变|照旧/),
              adjacentResponse(turns[edit][1], reply: turns[last][0], allowingRollback: true),
              let offset = history.order[turns[edit][1].id], history.order[turns[last][0].id] == offset + 1
        else { return nil }
        var theme = [String]()
        _ = subject.score(turns[edit][0].text, matches: &theme)
        guard subject.strongTopic(in: theme) else { return nil }
        var match: Int?
        for i in turns[..<edit].suffix(nearbyTurns).indices.reversed() {
            let pair = turns[i], text = pair[0].text
            guard recent.contains(pair[0].id), recent.contains(pair[1].id), !startsScope(text),
                  history.localPairs[pair[0].id]?.updatedUserText == nil,
                  let prior = history.order[pair[1].id], history.order[turns[i + 1][0].id] == prior + 1 else { break }
            if text.utf8.count > 512 { continue }
            var terms = [String]()
            _ = subject.score(text, matches: &terms)
            if subject.strongTopic(in: Set(terms).intersection(theme)) {
                guard match == nil else { return nil }
                match = i
            }
        }
        guard let match else { return nil }
        var bytes = 0
        for i in [match, edit, last] {
            let pair = turns[i], user = pair[0]
            guard recent.contains(user.id), recent.contains(pair[1].id),
                  let grant = history.localPairs[user.id], grant.reply == pair[1].id,
                  !grant.derived, !history.restrictedIDs.contains(grant.reply),
                  grant.updatedUserText == nil, grant.updatedAssistantText == nil,
                  user.text.utf8.count <= 512, pair[1].text.utf8.count <= 768,
                  !user.text.contains(/[?？]/), RecallPolicy.direct(user.text) == user.text else { return nil }
            bytes += user.text.utf8.count + pair[1].text.utf8.count
        }
        return bytes <= budget ? turns[match][0].id : nil
    }

    /// After these turns leave the recent transcript, only a user original
    /// that already ranked highly can locate its two immediate neighbours.
    /// Keep the user's words. A proposal must travel with its original role.
    mutating func retainEarlierThread(_ subject: HistoryQuery, in history: ChatHistory,
                                      recent: Set<UUID>, ranked: [UUID]) {
        let turns = history.taskTurns
        // Nearby search can already have paired a weak assistant match
        // with its user. Preserve those originals and their priority. Only
        // add this older thread if both fit the same evidence budget.
        guard turns.count > Self.nearbyTurns, suppressed.isEmpty, retained.isEmpty,
              quotes.allSatisfy({ $0.position == "task" && $0.original.role == .user &&
                  $0.text == $0.original.text && history.localPairs[$0.original.id]?.derived == false }) else { return }
        for id in ranked.prefix(3) {
            guard let anchor = history.localPairs[id], anchor.reply != id,
                  anchor.slot < turns.endIndex - Self.nearbyTurns,
                  let thread = Self.linkedThread(subject, in: history, recent: recent, selected: [id], earlier: true),
                  // A direct amendment stands with the original even if
                  // the next turn is a quotation, not part of the decision.
                  let next = thread.dropFirst().first,
                  thread.count >= 3 || DecisionResponse(next[0].text) != nil || Self.amendment(next[0].text),
                  thread.contains(where: { !ranked.contains($0[0].id) }) else { continue }
            var group = [(Message, DecisionRelation?)]()
            for index in thread.indices {
                let user = thread[index][0]
                if index > thread.startIndex, DecisionResponse(user.text) != nil || Self.hasChoice(user.text) {
                    group.append((thread[index-1][1], nil))
                }
                group.append((user, nil))
            }
            retain(group, in: history, recent: recent)
            return
        }
    }

    // This links verbatim turns for fitting only. A limited withdrawal can
    // change one field and leave another alone. Never infer the resulting
    // value or treat these phrases as permission to act.
    static func revisitsEdit(_ edit: String, _ followUp: String) -> Bool {
        guard edit.utf8.count <= 240, followUp.utf8.count <= 240,
              followUp.contains(/撤[回销]|作废|恢复.{0,6}(?:原|之前)|(?i:\b(?:revert|undo|scratch)\b)/),
              edit.contains(/改|换成|(?i:\b(?:chang(?:e|ed)|switched|moved|updated|swap(?:ped)?)\b)/),
              !startsScope(edit), !edit.contains(/[?？]/), !followUp.contains(/[?？]/),
              !followUp.contains(/^(?:新任务|换话题)|如果|假设|(?i:\b(?:if|unless|example|new task|new topic)\b)/),
              RecallPolicy.direct(followUp) == followUp, RecallPolicy.direct(edit) == edit else { return false }
        // Elliptical changes can leave the original subject implicit.
        // Only link a leading edit with its own adjacent reversal. Treat
        // a named object before the change as a separate decision.
        if edit.contains(/^(?:请|我|我们)?(?:改|换成)|^(?i:(?:please )?(?:change|swap|move)\b)/) {
            return true
        }
        let words = HistoryQuery(edit)
        var common = [String]()
        _ = words.score(followUp, matches: &common)
        return common.contains { $0.count >= 4 || $0.unicodeScalars.first?.properties.isIdeographic == true } ||
            followUp.contains(/刚才|上次|(?i:\b(?:previous|that|last)\b)/)
    }

    static func linkedThread(_ subject: HistoryQuery, in history: ChatHistory,
                                     recent: Set<UUID>, selected: Set<UUID>, earlier: Bool) -> ArraySlice<[Message]>? {
        let keys = subject.identifiers
        let slots = selected.compactMap { history.localPairs[$0]?.slot }
        guard slots.count == selected.count, let first = slots.min() else { return nil }
        let turns = history.taskTurns
        func terms(_ text: String) -> Set<String> {
            var hits = [String]()
            _ = subject.score(text, matches: &hits)
            return Set(hits)
        }
        func eligible(_ pair: [Message], rollback: Bool = false) -> Bool {
            guard let grant = history.localPairs[pair[0].id], grant.reply == pair[1].id,
                  !grant.derived, !history.restrictedIDs.contains(grant.reply),
                  pair[0].text.utf8.count <= 512, pair[1].text.utf8.count <= 768 else { return false }
            if earlier {
                guard !recent.contains(pair[0].id), !recent.contains(pair[1].id),
                      history.original(forSelectedReply: pair[1].id)?.id == pair[0].id else { return false }
            } else if !recent.contains(pair[0].id) || !recent.contains(pair[1].id) { return false }
            return (rollback || !startsScope(pair[0].text)) && RecallPolicy.direct(pair[0].text) == pair[0].text
        }
        // A selected acknowledgement can end a short thread. Check at
        // most two preceding turns for the user's original question.
        // Earlier results must start at the ranked user, never a neighbour.
        for root in (earlier ? first : first - 2)...first where turns.indices.contains(root) {
            let anchor = turns[root]
            guard eligible(anchor) else { continue }
            let theme = terms(anchor[0].text)
            guard theme.count >= 2, keys.isSubset(of: theme) else { continue }
            if earlier, theme.intersection(subject.searchTerms).count < 3 { continue }
            let original = HistoryQuery(anchor[0].text)
            let subjectTerms = Set(original.searchTerms)
            var group: Set<UUID> = [anchor[0].id]
            var needsBoth = false
            var weakJoin = false
            var personalJoin = false
            var detail = false
            var terse = !earlier && selected.contains(anchor[0].id) &&
                theme.intersection(subject.searchTerms).count >= 3 && anchor[1].text.utf8.count <= 96
            let specific = subject.strongTopic(in: theme)
            let reversal = !earlier && specific &&
                turns.indices.contains(root + 2) &&
                revisitsEdit(turns[root + 1][0].text, turns[root + 2][0].text)
            var bytes = anchor[0].text.utf8.count + anchor[1].text.utf8.count
            for i in turns.indices.suffix(from: root + 1).prefix(2) {
                let pair = turns[i], previous = turns[i - 1][1]
                let user = pair[0].text
                bytes += user.utf8.count + pair[1].text.utf8.count
                // Only keep an undo with its immediate change. This is
                // priority among recent originals, not a computed state.
                let response = DecisionResponse(user)
                var rollback = reversal && i == root + 2
                if !earlier, specific, i == root + 1, revisitsEdit(anchor[0].text, user) { rollback = true }
                if !earlier, i == root + 2, case .undo(1)? = response,
                   amendment(turns[i - 1][0].text) { rollback = true }
                guard bytes <= budget, eligible(pair, rollback: rollback),
                      adjacentResponse(previous, reply: pair[0], allowingRollback: rollback),
                      let offset = history.order[previous.id], history.order[pair[0].id] == offset + 1 else { break }
                terse = terse && pair[1].text.utf8.count <= 96
                let matches = terms(user)
                let shared = theme.intersection(matches)
                let answers = previous.text.contains(where: { "?？".contains($0) })
                let direct = reversal || rollback || amendment(user) || response != nil || hasChoice(user)
                var hits = [String]()
                _ = original.score(user, matches: &hits)
                // A shared preposition must not turn one incidental noun
                // into two independent links. Keep Han word pairs intact.
                let overlap = subjectTerms.intersection(hits)
                // Only a corroborated acknowledgement may locate the user
                // turn in another language. Keep both roles, not a value
                // inferred from the assistant.
                let echo = theme.intersection(terms(RecallPolicy.direct(pair[1].text)))
                // A short result may point straight back to the named
                // attempt. Keep the roles and both complete originals.
                let refersBack = !earlier && specific && keys.isEmpty && i == root + 1 && !answers &&
                    pair[1].text.utf8.count <= 240 && selected.contains(anchor[0].id) &&
                    (user.contains(/^(?:这[次回]|(?i:it|that|this)\b)/) ||
                     (anchor[0].text.contains(/重新|再次|(?i:\b(?:again|another)\b)/) &&
                      !HistoryQuery(user).hasIdentifier &&
                      (user.contains(/(?i:\bit\b)|它/) || subject.strongTopic(in: matches.subtracting(theme)))))
                let linked = direct || refersBack || (!shared.isEmpty && (overlap.count >= 2 || answers)) ||
                    (echo.count >= 3 && selected.contains(pair[0].id))
                if !keys.isEmpty, !linked || reversal || rollback {
                    let named = HistoryQuery(user).identifiers
                    // A different identifier before the edit verb points
                    // at a separate object even when its fields match.
                    let field = shared.subtracting(keys).intersection(subjectTerms)
                    if !named.isEmpty && named.isDisjoint(with: keys) {
                        guard reversal, i == root + 1, !field.isEmpty, named.count == 1,
                              let change = user.firstMatch(of: /改[为成]|换成|(?i:\b(?:to|with)\b)/),
                              !HistoryQuery(String(user[..<change.range.lowerBound])).hasIdentifier else { break }
                    }
                }
                if terse, i == root + 2, weakJoin {
                    // Two terse, explicit changes may omit the subject.
                    // One reply on its own cannot establish that relation.
                    let change = turns[i - 1][0].text
                    if reversal { detail = true }
                    else if change.contains(/改|(?i:\bchang(?:e|ed)\b)/),
                       direct || user.contains(/(?i:\b(?:undo|scratch|revert)\b)|撤[回销]|作废/) {
                        detail = true
                    }
                }
                if !linked {
                    // Later details can be split between two short
                    // statements. Do not give an isolated weak hit priority.
                    guard theme.count >= 3, pair[1].text.utf8.count <= 240 else { break }
                    let sideDetail = overlap.contains { term in
                        !theme.contains(term) && (term.count >= 4 ||
                            term.unicodeScalars.first?.properties.isIdeographic == true)
                    }
                    let fields = matches.subtracting(theme)
                    if terse, !detail {
                        let named = fields.intersection(subject.searchTerms).contains {
                            $0.count >= 4 || $0.unicodeScalars.first?.properties.isIdeographic == true
                        }
                        // A contrasting clause continues the prior sentence.
                        detail = named || user.lowercased().contains(/^(?:但|不过|而且|but\b|however\b)/)
                    }
                    if !answers, !sideDetail, fields.count < 2 {
                        let line = user.lowercased()
                        let pointer = line.contains(/[这那]\p{Han}|\b(?:these|those|this|that)\b/)
                        if !pointer || (!earlier && line.contains(/^(?:we|they|he|she|it)\b/)) {
                            if line.contains(/我[们俩]|[他她它]|\b(?:he|she|they|it|we|them)\b/) {
                                if earlier, i > root + 1, !anchor[1].text.contains(where: { "?？".contains($0) }) { break }
                                if !earlier && personalJoin { weakJoin = true }
                                personalJoin = true
                            } else if terse {
                                weakJoin = true
                            } else { break }
                        }
                    }
                    needsBoth = true
                }
                group.insert(pair[0].id)
            }
            if needsBoth && group.count != 3 { continue }
            if weakJoin {
                guard terse else { continue }
                if !detail {
                    // Two replies in a different language can still share
                    // a term, including an inflected stem, with each other.
                    let a = turns[root + 1][0].text, b = turns[root + 2][0].text
                    let initial = anchor[0].text
                    let left = stems(a), right = stems(b)
                    let overlaps = !left.isDisjoint(with: right)
                    if !overlaps || a.contains(/\p{Han}/) == initial.contains(/\p{Han}/) {
                        // An explicit partial reversion links the last
                        // two fields only if it also connects back to
                        // the initial statement. An isolated shared word
                        // (or an unrelated pair of edits) is insufficient.
                        guard specific, keys.isEmpty,
                              b.contains(/撤[回销]|作废|(?i:\b(?:revert|undo|scratch|go back)\b)/) else { continue }
                        func names(_ text: String) -> Set<Substring> {
                            Set(text.split(whereSeparator: { !$0.isLetter }).dropFirst().filter {
                                $0.count >= 2 && $0.first?.isUppercase == true
                            })
                        }
                        let revisits = !subjectTerms.isDisjoint(with: HistoryQuery(b).searchTerms)
                        let replaces = a.contains(/(?i:\b(?:this|that)\b)|[这那]\p{Han}/)
                        let connects = overlaps || !names(a).isDisjoint(with: names(b))
                        guard (overlaps && !stems(initial).isDisjoint(with: left)) ||
                            (revisits && (connects || replaces)) else { continue }
                    }
                }
            }
            if group.count > selected.count, selected.isSubset(of: group) {
                let end = root + group.count
                // An explicit adoption can itself be withdrawn. Preserve
                // just the adjacent qualification with the same evidence.
                // Do not promote the proposal or compute a replacement.
                if history.withdrawal(afterAdoptionAt: end - 1) != nil,
                   eligible(turns[end], rollback: true),
                   bytes + turns[end][0].text.utf8.count + turns[end][1].text.utf8.count <= budget {
                    return turns[root...end]
                }
                return turns[root..<end]
            }
        }
        return nil
    }
}

extension ChatHistory {
    // Only an immediate, explicit retraction of an actual acceptance can
    // qualify it. Retain the user's full wording, including partial changes.
    func withdrawal(afterAdoptionAt slot: Int) -> Message? {
        guard taskTurns.indices.contains(slot + 1), case .adopt? = DecisionResponse(taskTurns[slot][0].text)
        else { return nil }
        let reply = taskTurns[slot][1], next = taskTurns[slot + 1][0]
        guard let position = order[reply.id], order[next.id] == position + 1,
              let grant = localPairs[next.id], !grant.derived, !restrictedIDs.contains(grant.reply),
              TaskContext.adjacentResponse(reply, reply: next, allowingRollback: true),
              RecallPolicy.direct(next.text) == next.text,
              next.text.contains(/^(?:我(?:们)?只?)?撤[回销][^，。]{0,10}(?:采纳|接受)|^(?i:(?:I |we )?(?:withdraw|retract) (?:my |that |the |our )?acceptance\b)/)
        else { return nil }
        return next
    }
}

extension TaskContext {
    /// Repeated mentions of an object and a distinct detail by the user
    /// can be widely separated. Do not let ranking the two strongest hits
    /// erase a prerequisite, or infer the status of any of these statements.
    mutating func retainSharedSubject(_ question: String, in history: ChatHistory,
                                      recent: Set<UUID>, selected: inout Set<UUID>) {
        let turns = history.taskTurns
        guard !clarify, !history.previousUnavailable, turns.count > 8, question.utf8.count <= 1024,
              !Self.continues(question), !Self.startsScope(question), !Self.hasChoice(question),
              !Self.historical(question), RecallPolicy.direct(question) == question else { return }
        let topic = Self.recentSubject(question)
        let identifiers = topic.identifiers
        let words = Set(topic.searchTerms)
        guard identifiers.count <= 1, words.count >= 3 else { return }
        // Only consider an unambiguous, repeated proper name in the
        // middle of a sentence. "Harbor East" is not "Harbor". This
        // affects priority only, never access or the truth of a claim.
        func singleName(in text: String) -> String? {
            var name: String?
            // A sentence-initial preposition is outside the name, even
            // though capitalization would join it to the next token.
            let body = text.replacing(/^(?:For|At|In|On|About|From)[ \t]+/, with: " ")
            for match in body.matches(of: /\b\p{Lu}[\p{L}\p{M}-]+(?:[ \t]+\p{Lu}[\p{L}\p{M}-]+)*\b/) {
                guard match.range.lowerBound != body.startIndex else { continue }
                if let before = body[..<match.range.lowerBound].last(where: { !$0.isWhitespace }),
                   ".!?".contains(before) { continue }
                let token = match.output.lowercased()
                guard token.count >= 4, words.contains(token),
                      name == nil || name == token else { return nil }
                name = token
            }
            return name
        }
        let name = identifiers.isEmpty ? singleName(in: question) : nil
        // Each admission needs an independent match. A shared code or
        // general verb alone is not a field or subject.
        func sufficient(_ hits: Set<String>) -> Bool {
            guard identifiers.isSubset(of: hits) else { return false }
            let detail = hits.subtracting(identifiers)
            // A common field can belong to several subjects. Two ordinary
            // words alone cannot bind the owner of that field across gaps.
            return detail.count >= 3 ||
                ((!identifiers.isEmpty || name.map(detail.contains) == true) &&
                 detail.lazy.filter { $0.count >= 4 }.prefix(2).count == 2)
        }
        var shared = words
        var anchors = [Int]()
        var bytes = 0
        for i in turns.indices.reversed() {
            let user = turns[i][0]
            guard let index = history.order[user.id] else { return }
            if let key = history.keyed {
                if index >= key.range.upperBound { continue }
                if index < key.range.lowerBound { break }
            }
            if history.keyed == nil, !history.inCurrentSegment(i) { break }
            guard user.text.utf8.count <= 512,
                  let pair = history.localPairs[user.id], !pair.usesMemory,
                  pair.updatedUserText == nil, pair.updatedAssistantText == nil,
                  !history.restrictedIDs.contains(user.id) || pair.parents?.isEmpty == false else { continue }
            if user.text.contains(/[?？]/) {
                // A question may establish the subject of a proposal, not
                // a decision. It qualifies only with direct user adoption.
                guard turns.indices.contains(i + 1),
                      case .adopt? = DecisionResponse(turns[i + 1][0].text) else { continue }
            }
            bytes += user.text.utf8.count
            guard bytes <= Self.nearbyUserBytes else { return }
            var overlap = [String]()
            _ = topic.score(user.text, matches: &overlap)
            guard overlap.count >= 2, sufficient(words.intersection(overlap)),
                  RecallPolicy.direct(user.text) == user.text,
                  HistoryQuery(user.text).identifiers == identifiers else { continue }
            if let name, overlap.contains(name), overlap.count == 2,
               singleName(in: user.text) != name { continue }
            let common = shared.intersection(overlap)
            // No chain by transitivity. All members, including the initial
            // condition, must still share the same anchors with the question.
            guard sufficient(common), anchors.count < 6 else { return }
            shared = common
            anchors.append(i)
        }
        guard anchors.count >= (topic.hasIdentifier ? 2 : 3),
              let newest = anchors.first, let oldest = anchors.last, newest - oldest >= anchors.count else { return }
        if identifiers.isEmpty, shared.count == 2 {
            guard let name, anchors.allSatisfy({ singleName(in: turns[$0][0].text) == name }) else { return }
        }
        // Keep a directly adopted proposal with its actual user response.
        // Do not extend an older excerpt to a missing or unchecked answer.
        for i in anchors where turns.indices.contains(i + 1) {
            let reply = turns[i][1], next = turns[i+1][0]
            guard case .adopt? = DecisionResponse(next.text) else { continue }
            guard recent.contains(reply.id), recent.contains(next.id), recent.contains(turns[i+1][1].id),
                  Self.adjacentResponse(reply, reply: next),
                  let before = history.order[reply.id], history.order[next.id] == before + 1,
                  let decision = history.localPairs[next.id], !decision.derived,
                  !history.restrictedIDs.contains(next.id),
                  decision.updatedUserText == nil, decision.updatedAssistantText == nil else { return }
            anchors.append(i+1)
        }
        var group = Set<UUID>()
        var additions = [Quote]()
        var cost = 0
        let existing = Set(quotes.map(\.original.id))
        for i in Set(anchors).sorted() {
            let turn = turns[i], user = turn[0], reply = turn[1]
            if suppressed.contains(user.id), !selected.contains(user.id), !existing.contains(user.id) { return }
            if recent.contains(user.id) {
                guard recent.contains(reply.id) else { return }
                cost += user.text.utf8.count + reply.text.utf8.count
            } else {
                guard let pair = history.localPairs[user.id],
                      history.taskSource(.init(user.id, version: pair.revision, position: "task"))?.message.id == user.id
                else { return }
                if !existing.contains(user.id) {
                    additions.append(.init(original: user, text: user.text, score: 9))
                }
            }
            group.insert(user.id)
        }
        for id in selected.subtracting(group) {
            guard let pair = history.localPairs[id], turns.indices.contains(pair.slot) else { return }
            cost += turns[pair.slot].reduce(0) { $0 + $1.text.utf8.count }
        }
        let total = quotes + additions
        guard total.count <= 6, total.reduce(cost, { $0 + $1.text.utf8.count }) <= Self.budget else { return }
        if !group.isSubset(of: recent) {
            // Existing source locators and the final fitted dependency set
            // are mandatory for a mixed native-message and excerpt group.
            if !group.isDisjoint(with: recent) { decisionGroup.formUnion(group) }
            suppressed.formUnion(group.subtracting(recent))
            quotes = total
        }
        selected.formUnion(group.intersection(recent))
    }
}
