import AidesCore
import Foundation

/// Relations between cited originals in a direct local reply. These are
/// neither tool receipts nor instructions to an executor.
enum DecisionRelation: String {
    case adoption = "adoption request"
    case change = "change request, not proof of execution"
    case earlier = "earlier intent"
    case requested = "requested version"
    case withdrawn = "change user requested to undo"
    case rollback = "rollback request, not proof of execution"
}

enum DecisionResponse {
    case adopt, reply, change, undo(Int)

    /// Only a complete, unqualified user response links adjacent turns.
    /// An excerpt, a quotation or a conditional must speak for itself.
    init?(_ text: String) {
        guard text.utf8.count <= 128 else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard line.contains("撤") || line.contains("你") || line.contains("undo ") ||
              line.contains("you") else { return nil }
        if line.wholeMatch(of: /(?:(?:我|我们)?(?:接受|采纳)你的建议|(?:i|we) (?:accept|adopt) your (?:suggestion|recommendation|proposal))[。.!！]?/) != nil {
            self = .adopt
        } else if line.wholeMatch(of: /(?:(?:请)?撤[销回](?:上次|最后一次|上一次|刚才的)(?:修改|改动|更正)|(?:please )?undo (?:the )?(?:last|previous) (?:change|revision))[。.!！]?/) != nil {
            self = .undo(1)
        } else if line.wholeMatch(of: /(?:(?:请)?撤[销回](?:最后|前|上)[两二2]次(?:修改|改动|更正)|(?:please )?undo (?:the )?last (?:two|2) (?:changes|revisions))[。.!！]?/) != nil {
            self = .undo(2)
        } else if line.contains(/你的建议|你(?:刚才?)?(?:提|说)的|\b(?:your (?:suggestion|recommendation|proposal)|you (?:just )?(?:suggested|mentioned|proposed))\b/),
                  RecallPolicy.direct(text) == text {
            // A direct reference may accept, qualify or reject a proposal.
            // Preserve the relationship, not a guessed outcome.
            self = .reply
        } else { return nil }
    }
}

extension TaskContext {
    /// Reuse only the uninterrupted, authorized suffix. Protect the group
    /// together on the first fit and any retry against the actual template.
    mutating func retainDecisions(_ question: String, in history: ChatHistory, recent: Set<UUID>, ranked: [UUID]) {
        let turns = history.taskTurns.suffix(Self.nearbyTurns)
        guard turns.count >= 2, !clarify, !history.previousUnavailable, question.utf8.count <= 1024 else { return }
        let lastMention = history.keyed?.lastMention
        for i in turns.indices.reversed() where i > turns.startIndex {
            let decision = turns[i][0]
            guard let response = DecisionResponse(decision.text) ?? (lastMention == decision.id ? .change : nil) else { continue }
            guard !Self.historical(question), !Self.startsScope(question), !Self.hasChoice(question) else { return }
            let request = turns[i - 1][0], answer = turns[i - 1][1]
            let query = HistoryQuery(String(question.prefix { !"?？".contains($0) }))
            var group: [(Message, DecisionRelation?)]
            let field: String?
            switch response {
            case .adopt, .reply:
                // Retain the actual proposal and its request as an unverified
                // pair. Do not convert assistant text into a user value.
                guard Self.adjacentResponse(answer, reply: decision),
                      history.localPairs[request.id]?.derived == false,
                      !history.restrictedIDs.contains(answer.id), request.text.utf8.count <= 512,
                      RecallPolicy.direct(request.text) == request.text else { return }
                var shared = [String]()
                _ = query.score(request.text, matches: &shared)
                guard (query.identifiers.count == 1 && (query.identifierSupport(in: request.text) ?? 0) > 0) ||
                        (!query.hasIdentifier && query.coversSubject(shared) &&
                            (ranked.contains(request.id) || recent.contains(request.id))) else { return }
                let relation: DecisionRelation?
                if case .adopt = response { relation = .adoption } else { relation = nil }
                group = [(request, nil), (answer, nil), (decision, relation)]
                field = nil
            case .change:
                // A proposed change and an assistant's claim of success
                // are distinct. Only a complete ID-bound edit is labeled.
                guard let users = history.keyed?.consecutiveVersions(in: turns[...i]) else { continue }
                group = users.enumerated().map { offset, user in (user, offset == 0 ? nil : .change) }
                field = nil
            case .undo(let count):
                let users: [Message]
                if let key = history.keyed {
                    guard let versions = key.consecutiveVersions(in: turns[..<i]) else { return }
                    users = versions
                    field = nil
                } else {
                    guard let versions = Self.fieldVersions(in: turns[..<i]),
                          Self.continues(question) || question.lowercased().contains(versions.field) else { return }
                    users = versions.users
                    field = versions.field
                }
                guard users.count > count else { return }
                let index = users.count - count - 1
                group = users.enumerated().map { offset, user in
                    (user, offset == index ? .requested : (offset > index ? .withdrawn : .earlier))
                }
                if let key = history.keyed, !key.statesInitialValue(users[0].text, for: question) {
                    group[0].1 = nil
                }
                group.append((decision, .rollback))
            }
            // No competing later change or scope transition can be ignored.
            for pair in turns[(i + 1)...] {
                let line = pair[0].text
                guard line.utf8.count <= 1024, !Self.startsScope(line), !Self.amendment(line),
                      !Self.hasChoice(line), field.map({ !line.lowercased().contains($0) }) ?? true,
                      query.identifierSupport(in: line) == nil else { return }
            }
            retain(group, in: history, recent: recent)
            return
        }
    }

    private mutating func retain(_ group: [(Message, DecisionRelation?)], in history: ChatHistory, recent: Set<UUID>) {
        var next: Int?
        let ids = Set(group.map { $0.0.id })
        var updated = quotes.filter { !ids.contains($0.original.id) }
        var compact = [Quote]()
        for (message, relation) in group {
            guard let pair = history.localPairs[message.id], !pair.usesMemory,
                  pair.updatedUserText == nil, pair.updatedAssistantText == nil,
                  !history.restrictedIDs.contains(message.id) || pair.parents?.isEmpty == false,
                  let order = history.order[message.id], next == nil || next == order,
                  history.keyed?.range.contains(order) != false else { return }
            next = order + (message.role == .user && !ids.contains(pair.reply) ? 2 : 1)
            let position = message.role == .assistant ? "task/pair" : "task"
            let quote = Quote(original: message, text: message.text, score: 10, position: position, relation: relation)
            if recent.contains(message.id) { compact.append(quote); continue }
            let source = SourceLocation(message.id, version: pair.revision, position: position)
            guard history.taskSource(source)?.message.text == message.text else { return }
            updated.append(quote)
        }
        guard updated.count <= 6, updated.reduce(0, { $0 + $1.text.utf8.count }) <= Self.budget else { return }
        // Short exchanges should keep their native roles. Only prepare a
        // second rendering when a long omitted answer would save space.
        if compact.count == group.count, group.contains(where: { message, _ in
            guard let pair = history.localPairs[message.id], !ids.contains(pair.reply),
                  history.taskTurns.indices.contains(pair.slot) else { return false }
            return history.taskTurns[pair.slot][1].text.utf8.count > 768
        }) { compactDecision = compact }
        quotes = updated
        // Mixed groups bridge two forms of history. Priority keeps them
        // together in a request, but replay also needs the recent decision.
        if !compact.isEmpty, compact.count < group.count { decisionGroup = ids }
        retained.formUnion(ids.intersection(recent))
        suppressed.formUnion(ids)
    }

    /// Prepare only a fallback for the *same* checked recent turns. The
    /// fitter may use it if it had to remove the entire protected group.
    func compactEvidence(_ question: String, in history: ChatHistory, recent: Set<UUID>,
                         dated: Bool) -> [PlanDependencies.CompactEntry] {
        let group = compactDecision.isEmpty
            ? Self.authoredRevision(question, turns: history.taskTurns).map { Quote(original: $0, text: $0.text, score: 10) }
            : compactDecision
        guard !group.isEmpty else { return [] }
        let ids = Set(group.map(\.original.id))
        guard ids.isSubset(of: recent), retained.isSubset(of: ids) else { return [] }
        var result = [PlanDependencies.CompactEntry]()
        for quote in group {
            let message = quote.original
            guard let pair = history.localPairs[message.id], pair.updatedAssistantText == nil,
                  recent.contains(pair.reply) else { return [] }
            let source = SourceLocation(message.id, version: pair.revision, position: quote.position)
            guard let checked = history.taskSource(source), checked.message.role == message.role,
                  checked.message.text == message.text, quote.text == message.text else { return [] }
            result.append((source, message.text, quote.label(dated: dated), message.role, checked.choice))
        }
        return result
    }
}
