import AidesCore
import Foundation

extension TaskContext {
    /// A strong topic hit can be the start of an exchange, with the
    /// concrete detail and its correction in the next short replies. Only
    /// affect deletion order for ordinary pairs already in this request.
    static func retainRecentThread(_ question: String, in history: ChatHistory,
                                   recent: Set<UUID>, selected: inout Set<UUID>) {
        guard (1...2).contains(selected.count), recent.count > 8, question.utf8.count <= 512,
              !historical(question), !continues(question), !startsScope(question), !hasChoice(question) else { return }
        let subject = HistoryQuery(String(question.prefix { !"?？".contains($0) }))
        let keys = subject.identifiers
        guard keys.count <= 1, subject.searchTerms.count >= 2 else { return }
        let slots = selected.compactMap { history.localPairs[$0]?.slot }
        guard slots.count == selected.count, let first = slots.min() else { return }
        let turns = history.taskTurns
        func terms(_ text: String) -> Set<String> {
            var hits = [String]()
            _ = subject.score(text, matches: &hits)
            return Set(hits)
        }
        func eligible(_ pair: [Message]) -> Bool {
            guard recent.contains(pair[0].id), recent.contains(pair[1].id),
                  let grant = history.localPairs[pair[0].id], grant.reply == pair[1].id,
                  !grant.derived, !history.restrictedIDs.contains(grant.reply),
                  pair[0].text.utf8.count <= 512, pair[1].text.utf8.count <= 768 else { return false }
            return !startsScope(pair[0].text) && RecallPolicy.direct(pair[0].text) == pair[0].text
        }
        // A selected acknowledgement can end a short thread. Check at
        // most two preceding turns for the user's original question.
        for root in (first - 2)...first where turns.indices.contains(root) {
            let anchor = turns[root]
            guard eligible(anchor) else { continue }
            let theme = terms(anchor[0].text)
            guard theme.count >= 2, keys.isSubset(of: theme) else { continue }
            let original = HistoryQuery(anchor[0].text)
            let subjectTerms = Set(original.searchTerms)
            var group: Set<UUID> = [anchor[0].id]
            var needsBoth = false
            var bytes = anchor[0].text.utf8.count + anchor[1].text.utf8.count
            for i in turns.indices.suffix(from: root + 1).prefix(2) {
                let pair = turns[i], previous = turns[i - 1][1]
                let user = pair[0].text
                bytes += user.utf8.count + pair[1].text.utf8.count
                guard bytes <= budget, eligible(pair), adjacentResponse(previous, reply: pair[0]),
                      let offset = history.order[previous.id], history.order[pair[0].id] == offset + 1 else { break }
                let matches = terms(user)
                let shared = theme.intersection(matches)
                let answers = previous.text.contains(where: { "?？".contains($0) })
                let direct = amendment(user) || DecisionResponse(user) != nil || hasChoice(user)
                var hits = [String]()
                _ = original.score(user, matches: &hits)
                // A shared preposition must not turn one incidental noun
                // into two independent links. Keep Han word pairs intact.
                let overlap = subjectTerms.intersection(hits)
                // Only a corroborated acknowledgement may locate the user
                // turn in another language. Keep both roles, not a value
                // inferred from the assistant.
                let echo = theme.intersection(terms(RecallPolicy.direct(pair[1].text)))
                let linked = direct || (!shared.isEmpty && (overlap.count >= 2 || answers)) ||
                    (echo.count >= 3 && selected.contains(pair[0].id))
                if !linked {
                    // Two short replies can divide the answer among them.
                    // Require corroboration at *both* joins. Only sharing
                    // one word with the question cannot start a chain.
                    guard theme.count >= 3, pair[1].text.utf8.count <= 240 else { break }
                    let sideDetail = overlap.contains { term in
                        !theme.contains(term) && (term.count >= 4 ||
                            term.unicodeScalars.first?.properties.isIdeographic == true)
                    }
                    if !keys.isEmpty {
                        let named = HistoryQuery(user).identifiers
                        guard named.isEmpty || !named.isDisjoint(with: keys) else { break }
                    }
                    let reference = user.lowercased().contains(/我[们俩]|[他她它]|[这那]\p{Han}|\b(?:he|she|they|it|we|them|these|those|this|that)\b/)
                    let fields = matches.subtracting(theme)
                    guard answers || sideDetail || reference || fields.count >= 2 else { break }
                    needsBoth = true
                }
                group.insert(pair[0].id)
            }
            if needsBoth && group.count != 3 { continue }
            if group.count > selected.count, selected.isSubset(of: group) {
                selected = group
                return
            }
        }
    }
}
