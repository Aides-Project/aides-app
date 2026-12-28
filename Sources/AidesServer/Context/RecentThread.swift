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
        guard !subject.hasIdentifier, subject.searchTerms.count >= 2 else { return }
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
            guard theme.count >= 2 else { continue }
            let original = HistoryQuery(anchor[0].text)
            var group: Set<UUID> = [anchor[0].id]
            var bytes = anchor[0].text.utf8.count + anchor[1].text.utf8.count
            for i in turns.indices.suffix(from: root + 1).prefix(2) {
                let pair = turns[i], previous = turns[i - 1][1]
                let user = pair[0].text
                bytes += user.utf8.count + pair[1].text.utf8.count
                guard bytes <= budget, eligible(pair), adjacentResponse(previous, reply: pair[0]),
                      let offset = history.order[previous.id], history.order[pair[0].id] == offset + 1 else { break }
                let shared = theme.intersection(terms(user))
                let answers = previous.text.contains(where: { "?？".contains($0) })
                let direct = amendment(user) || DecisionResponse(user) != nil || hasChoice(user)
                var overlap = [String]()
                if !shared.isEmpty { _ = original.score(user, matches: &overlap) }
                // Only a corroborated acknowledgement may locate the user
                // turn in another language. Keep both roles, not a value
                // inferred from the assistant.
                let echo = theme.intersection(terms(RecallPolicy.direct(pair[1].text)))
                guard direct || overlap.count >= 2 || (!shared.isEmpty && answers) ||
                        (echo.count >= 3 && selected.contains(pair[0].id)) else { break }
                group.insert(pair[0].id)
            }
            if group.count > selected.count, selected.isSubset(of: group) {
                selected = group
                return
            }
        }
    }
}
