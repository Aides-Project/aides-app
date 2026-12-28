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
    /// Recognize the field reference only. The complete user utterance,
    /// including any qualifications, remains the evidence for the reply.
    private static func undoTarget(_ text: String) -> String? {
        guard text.utf8.count <= 320, text.contains("撤") || text.lowercased().contains("undo "),
              !text.contains(where: { "?？".contains($0) }),
              RecallPolicy.direct(text) == text else { return nil }
        let line = text.lowercased()
        guard !line.contains(/如果|假设|\b(?:if|unless|when)\b/) else { return nil }
        let clause = line.prefix { !"，,。.!！;；\n".contains($0) }
        if let match = clause.wholeMatch(of: /(?:请)?(?:只)?撤[销回]([\p{L}\d]{1,28}?)(?:的)?(?:修改|改动|更正)/) {
            return String(match.1)
        }
        if let match = clause.wholeMatch(of: /(?:please )?undo (?:only )?(?:the )?change to (?:the )?([\p{L}\d ]{1,28})/) {
            return String(match.1)
        }
        return nil
    }

    /// Reuse only the uninterrupted, authorized suffix. Protect the group
    /// together on the first fit and any retry against the actual template.
    mutating func retainDecisions(_ question: String, in history: ChatHistory, recent: Set<UUID>, ranked: [UUID]) {
        let turns = history.taskTurns.suffix(Self.nearbyTurns)
        guard turns.count >= 2, !clarify, !history.previousUnavailable, question.utf8.count <= 1024 else { return }
        let lastMention = history.keyed?.lastMention
        for i in turns.indices.reversed() where i > turns.startIndex {
            let decision = turns[i][0]
            let direct = DecisionResponse(decision.text)
            let named = direct == nil && history.keyed == nil ? Self.undoTarget(decision.text) : nil
            guard let response = direct ?? (named != nil ? .undo(1) : (lastMention == decision.id ? .change : nil))
            else { continue }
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
                var firstUndo = i
                if let key = history.keyed {
                    guard let versions = key.consecutiveVersions(in: turns[..<i]) else { return }
                    users = versions
                    field = nil
                } else {
                    // Two adjacent, unconditional single undos can refer
                    // to the same field. Keep both turns as separate evidence.
                    if named == nil, count == 1, case .undo(1)? = DecisionResponse(request.text) {
                        firstUndo -= 1
                    }
                    guard let versions = Self.fieldVersions(in: turns[..<firstUndo], named: named),
                          Self.continues(question) || question.lowercased().contains(versions.field) else { return }
                    users = versions.users
                    field = versions.field
                }
                if named != nil {
                    // The initial message may contain other fields that
                    // were NOT restored. Never label it as the chosen version.
                    group = users.map { ($0, nil) }
                    group.append((decision, .rollback))
                    break
                }
                let depth = count + (i - firstUndo)
                guard users.count > depth else { return }
                let index = users.count - depth - 1
                group = users.enumerated().map { offset, user in
                    (user, offset == index ? .requested : (offset > index ? .withdrawn : .earlier))
                }
                if let key = history.keyed, !key.statesInitialValue(users[0].text, for: question) {
                    group[0].1 = nil
                }
                for turn in turns[firstUndo...i] { group.append((turn[0], .rollback)) }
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

    mutating func retain(_ group: [(Message, DecisionRelation?)], in history: ChatHistory, recent: Set<UUID>) {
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

    /// Protecting an earlier proposal must not crowd out a later user
    /// correction. Only change fit priority within the admitted transcript.
    mutating func retainLaterDecision(_ question: String, in history: ChatHistory, recent: Set<UUID>) {
        guard !clarify, !suppressed.isEmpty, question.utf8.count <= 1024,
              !Self.startsScope(question), !Self.historical(question) else { return }
        let selected = retained.union(quotes.map(\.original.id))
        let turns = history.taskTurns
        let anchors = selected.compactMap { id -> Int? in
            guard let pair = history.localPairs[id], pair.reply == id, turns.indices.contains(pair.slot),
                  turns.indices.contains(pair.slot + 1), selected.contains(turns[pair.slot][0].id),
                  selected.contains(turns[pair.slot + 1][0].id) else { return nil }
            return pair.slot
        }
        guard let root = anchors.max(), root + 2 < turns.endIndex,
              let request = history.original(forSelectedReply: turns[root][1].id) else { return }
        let subject = Self.recentSubject(question)
        // A brief assistant answer may leave out the object's name.
        // It cannot narrow the subject named by both user requests.
        var asked = [String]()
        _ = subject.score(RecallPolicy.direct(request.text), matches: &asked)
        let theme = Set(asked).intersection(subject.searchTerms)
        guard subject.strongTopic(in: theme) else { return }
        // A question can repeat the subject as its opening clause and
        // then ask about an earlier proposal. The verb in that second
        // clause need not recur in the later user correction.
        let heading = question.prefix { !"，,：:".contains($0) }
        let named: Bool
        if heading.endIndex < question.endIndex, request.text.hasPrefix(heading),
           request.text.dropFirst(heading.count).first?.isPunctuation == false {
            let title = HistoryQuery(String(heading)).searchTerms
            // A separate heading shared by several objects is not the
            // subject. At most one isolated term can be outside the title.
            named = subject.strongTopic(in: title) && theme.subtracting(title).count == 1
        } else { named = false }

        var extra = Set<UUID>()
        for i in turns.suffix(Self.nearbyTurns).indices.reversed() where i > root + 1 {
            let edit = turns[i][0], answer = turns[i][1]
            guard recent.contains(edit.id), recent.contains(answer.id),
                  edit.text.utf8.count <= 512, !edit.text.contains(/[?？]/) else { continue }
            var hits = [String]()
            _ = subject.score(edit.text, matches: &hits)
            if !theme.isSubset(of: hits) && !(named && edit.text.hasPrefix(heading)) {
                // Only an elliptical change can borrow its subject. It
                // must directly follow the selected exchange and precede
                // the already matched withdrawal, with neither edge missing.
                let previous = turns[root + 1][1]
                guard turns.indices.contains(i + 1), extra.contains(turns[i + 1][0].id),
                      theme.isDisjoint(with: hits), Self.amendment(edit.text),
                      !HistoryQuery(edit.text).hasIdentifier, Self.revisitsEdit(edit.text, turns[i + 1][0].text),
                      Self.adjacentResponse(previous, reply: edit),
                      let before = history.order[previous.id], history.order[edit.id] == before + 1 else { continue }
            }
            guard RecallPolicy.direct(edit.text) == edit.text else { continue }
            // A later mention can be the withdrawal itself, or a
            // recollection. Keep it beside the most recent complete pair.
            if extra.isEmpty { extra.insert(edit.id) }
            guard turns.indices.contains(i + 1) else { continue }
            let reply = turns[i + 1][0]
            guard Self.revisitsEdit(edit.text, reply.text) || DecisionResponse(reply.text) != nil else { continue }
            guard recent.contains(reply.id), Self.adjacentResponse(answer, reply: reply, allowingRollback: true),
                  let index = history.order[answer.id], history.order[reply.id] == index + 1 else { return }
            extra.formUnion([edit.id, reply.id])
            break
        }
        guard !extra.isEmpty else { return }
        retained.formUnion(extra)
        if !recent.contains(request.id) {
            decisionGroup.formUnion([request.id, turns[root][1].id, turns[root + 1][0].id])
            decisionGroup.formUnion(extra)
        }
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
