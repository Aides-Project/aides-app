import AidesCore
import Foundation

extension ChatHistory {
    /// LocalPair already checked the exact chat path, model and grant. Only
    /// ordinary answers with no external evidence may be compared here.
    struct ReportSource: Equatable, Sendable {
        let device: UUID
        let scope: Int
        let preference: Int

        init(_ pin: ContextRequest) {
            device = pin.deviceID
            scope = pin.scope.revision
            preference = pin.preferenceRevision
        }
    }

    // Polite requests may end in '?' too. Require a single direct
    // information or advice question before comparing repeated claims.
    static func reportQuestion(_ text: String, repeatedPromptReply: String? = nil) -> Bool {
        guard text.utf8.count <= 240, text.last == "?" || text.last == "？",
              !text.dropLast().contains(where: { ".。!！?？:：,，;；\n".contains($0) }) else { return false }
        let query = text.lowercased()
        let observation = query.contains(/^(?:did|does|has|have|is|are|was|were) (?:the|an?|this|that|my|our|there)\b/)
            || query.contains(/(?:如何|怎么样|了吗)[?？]$/)
        if let reply = repeatedPromptReply {
            // Exact repetition alone has no user-provided claim to compare.
            // Keep it unless this is a status poll with a substantive report.
            guard observation, reply.utf8.count <= 768, HistoryQuery(reply).searchTerms.count >= 2 else { return false }
        } else if !observation {
            // A contraction such as “what’s” has no Unicode word break before its apostrophe.
            guard query.contains(/^(?:how|what|why|which|where|who|when|(?:should|can|do) (?:i|we))(?:['’]s)?\s/)
                || query.contains(/怎么|多少|哪|几|谁|(?:有|要|可以).+吗[?？]$/) else { return false }
        }
        return RecallPolicy.direct(text) == text && !TaskContext.startsScope(text)
    }

    /// Different notes remain distinct even when the assistant keeps
    /// appending the same unsupported claim. Keep the original user IDs
    /// for fit order. Older search skips only their redundant answers.
    func noteEchoes(in turns: ArraySlice<[Message]>, question: String) -> Set<UUID> {
        var seen = Set<String>(), repeated = Set<String>()
        for pair in turns where pair[1].text.utf8.count <= 768 &&
            pair[0].text.utf8.count > pair[1].text.utf8.count {
            let answer = pair[1].text
            if !seen.insert(answer).inserted { repeated.insert(answer) }
        }
        var candidates = [String: HistoryQuery]()
        for text in repeated {
            let report = HistoryQuery(text)
            if report.searchTerms.count >= 2 || report.hasIdentifier { candidates[text] = report }
        }
        guard !candidates.isEmpty else { return [] }
        let query = HistoryQuery(question)
        var prior = [String: Int]()
        var source: ReportSource?
        var users = [String: Int]()
        var lower = Set<UUID>()
        for pair in turns where candidates[pair[1].text] != nil {
            users[pair[0].text, default: 0] += 1
        }
        for i in turns.indices {
            let user = turns[i][0], answer = turns[i][1]
            let origin = localPairs[user.id]?.reportSource
            if source != origin {
                source = origin
                prior.removeAll(keepingCapacity: true)
            }
            guard origin != nil, let report = candidates[answer.text] else { continue }
            guard user.text.utf8.count > answer.text.utf8.count,
                  users[user.text] == 1, !user.text.contains(where: { "?？".contains($0) }),
                  query.score(user.text) == 0, report.score(user.text) == 0,
                  !TaskContext.amendment(user.text), DecisionResponse(user.text) == nil else {
                prior[answer.text] = nil
                continue
            }
            if let previous = prior.updateValue(i, forKey: answer.text) {
                let next = turns[previous + 1][0].text
                guard DecisionResponse(next) == nil, !TaskContext.amendment(next), !TaskContext.hasChoice(next) else { continue }
                lower.insert(turns[previous][0].id)
            }
        }
        return lower
    }

    /// An assistant may repeat an unsupported statement while answering
    /// several tangential questions. Keep the last complete pair, including
    /// the proposal a later user response might accept, refuse or correct.
    /// Never derive a decision or an action from the number of occurrences.
    func repeatedReports(for question: String) -> Set<UUID> {
        guard !previousUnavailable, keyed == nil, taskTurns.count >= 3, question.utf8.count <= 512 else { return [] }
        func asks(_ text: String) -> Bool { text.last == "?" || text.last == "？" }
        let possible = taskTurns.lazy.filter {
            $0[0].text.utf8.count <= 240 && asks($0[0].text) && $0[1].text.utf8.count <= 768
        }
        guard possible.prefix(2).count == 2 else { return [] }
        let query = HistoryQuery(String(question.prefix { !"?？".contains($0) }))
        guard !query.hasIdentifier, query.namesSubject else { return [] }

        func overlap(_ text: String) -> Set<String> {
            var terms = [String]()
            _ = query.score(text, matches: &terms)
            return Set(terms)
        }

        // Preserve case. A second number or a quoted example is ambiguous.
        func numbered(_ text: String) -> Bool { text.utf8.contains { (48...57).contains($0) } }
        func value(_ text: String) -> Substring? {
            let tokens = text.split { !$0.isASCII || !$0.isLetter && !$0.isNumber && $0 != "-" }
            let values = tokens.filter { $0.contains(where: \.isNumber) }
            guard values.count == 1, let item = values.first, item.contains(where: \.isLetter) else { return nil }
            return item
        }

        // Require a direct user statement about the same subject. One
        // common word or a matching code alone cannot identify an echo.
        struct Claim {
            let value: Substring
            var subject: String = ""
            var relation: String = ""
            var lead: String = ""
            var tail: String = ""

            // The later answer may elaborate an earlier bare claim. Do not
            // discard a qualifier that the new wording no longer contains.
            func covers(_ old: Claim) -> Bool {
                guard value == old.value, subject == old.subject, relation == old.relation else { return false }
                if lead == old.lead && tail == old.tail { return true }
                return old.lead.isEmpty && old.tail.isEmpty && !subject.isEmpty &&
                    !(lead + " " + tail).contains(/不|未|无|别|否|禁止|\b(?:not|never|no|without)\b/)
            }
        }

        func payload(_ reply: String, to prompt: String, after original: String) -> Claim? {
            let shared = overlap(original)
            guard shared.count >= 2, RecallPolicy.direct(original) == original,
                  RecallPolicy.direct(reply) == reply else { return nil }
            if numbered(reply) {
                guard let previous = value(original), let key = value(reply), previous != key else { return nil }
                // A result identifier alone cannot collapse different objects,
                // times or polarities. Keep qualifiers on both sides of
                // the value as well as the whole subject, excluding only
                // a stand-alone attribution and the connective.
                // A shared identifier in the heading cannot collapse
                // independent findings in the rest of either answer.
                let prefix = reply[..<key.startIndex].lowercased()
                let suffix = reply[key.endIndex...]
                let boundary: (Character) -> Bool = { $0.isNewline || ".。!！?？;；".contains($0) }
                guard !prefix.contains(where: boundary),
                      suffix.drop(while: { !boundary($0) }).allSatisfy({ $0.isWhitespace || $0.isPunctuation })
                else { return nil }
                let clauses = prefix.split { $0.isNewline || ".。!！?？;；:：,，".contains($0) }
                for clause in clauses {
                    let words = overlap(String(clause)).intersection(shared)
                    guard words.count >= 2, words == shared || words.count >= 3 else { continue }
                    let ranges = words.compactMap { clause.range(of: $0) }
                    guard let start = ranges.map(\.lowerBound).min(), let end = ranges.map(\.upperBound).max() else { continue }
                    let lead = clause[..<start].trimmingCharacters(in: .whitespaces)
                    let source = lead.wholeMatch(of: /the|an?|建议|\p{Han}{1,8}摘要指出/) != nil ? "" : lead
                    let tail = reply[key.endIndex...].prefix { !$0.isNewline && !".。!！?？;；:：,，".contains($0) }
                    var detail = prefix[end...].trimmingCharacters(in: .whitespaces)
                    if detail.wholeMatch(of: /是|定为|用|is/) != nil { detail = "" }
                    else if detail.hasPrefix("仍然") { detail.removeFirst(2) }
                    return Claim(value: key, subject: String(clause[start..<end]), relation: detail,
                                 lead: source, tail: tail.trimmingCharacters(in: .whitespaces))
                }
                return nil
            }
            // A later question may qualify the subject more precisely than
            // the retelling does. Require the same support as for a numbered
            // claim, plus a verbatim assertion with new substantive words.
            let sentences = reply.split { $0.isNewline || ".。!！?？;；".contains($0) }
            let matches = sentences.filter { !shared.isDisjoint(with: overlap(String($0))) }
            guard matches.count == 1, let sentence = matches.first else { return nil }
            let parts = sentence.split { ":：,，".contains($0) }
            guard let clause = parts.first(where: { piece in
                let words = overlap(String(piece)).intersection(shared)
                return words == shared || words.count >= 3
            }), let start = shared.compactMap({ clause.range(of: $0, options: .caseInsensitive)?.lowerBound }).min()
            else { return nil }
            let text = clause[start...]
            let added = Set(HistoryQuery(String(text)).searchTerms).subtracting(HistoryQuery(original).searchTerms)
            guard added.count >= 2 else { return nil }
            // Preserve conditions on both sides of a comma. Only a short
            // attribution may precede the same assertion without qualifying it.
            let trim = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":：,，"))
            var lead = sentence[..<start].trimmingCharacters(in: trim).lowercased()
            var tail = sentence[clause.endIndex...].trimmingCharacters(in: trim)
            if lead == "the" { lead = "" }
            if lead.hasSuffix(" the") { lead = lead.dropLast(4).trimmingCharacters(in: trim) }
            if lead.wholeMatch(of: /(?:(?:from|per) )?(?:my|our|the) (?:notes?|report|summary|recap|suggestion)(?: says?)?/) != nil
                || lead.wholeMatch(of: /as (?:mentioned|noted)(?: earlier| above| before)?/) != nil
                || lead.wholeMatch(of: /(?:我(?:们)?的?)?建议是?|据[说称]|(?:交接)?记录显示|摘要指出/) != nil {
                lead = ""
            }
            if let advice = tail.range(of: "可以"), tail.count <= 12, !tail.contains(where: { ":：,，".contains($0) }),
               advice.lowerBound == tail.startIndex ||
               (tail[..<advice.lowerBound].count >= 2 && prompt.contains(tail[..<advice.lowerBound])) {
                tail = ""
            }
            return Claim(value: text, lead: lead, tail: tail)
        }

        var source: ReportSource?
        var anchor: String?
        var lastReport: (value: Claim, index: Int)?
        var lastQuestion: Int?
        var omitted = Set<UUID>()
        for i in taskTurns.indices {
            let user = taskTurns[i][0], answer = taskTurns[i][1]
            let origin = localPairs[user.id]?.reportSource
            if source != origin {
                source = origin
                lastReport = nil
                lastQuestion = nil
                anchor = nil
            }
            guard origin != nil else { continue }
            let text = user.text
            // A statement, new condition, quote or changed scope ends the
            // group. Never discard user decisions between repeated claims.
            guard answer.text.utf8.count <= 768, Self.reportQuestion(text), !numbered(text) else {
                lastReport = nil
                lastQuestion = nil
                anchor = text.utf8.count <= 512 && !text.contains(where: { "?？".contains($0) }) ? text : nil
                continue
            }
            // Intervening questions about other subjects do not turn an
            // unchanged status check into an independent confirmation.
            // A shared question word alone need not name the subject.
            let asked = overlap(text)
            if !asked.isEmpty, asked.count > 1 || (anchor.map { !asked.isDisjoint(with: overlap($0)) } ?? true) {
                if let previous = lastQuestion,
                   taskTurns[previous][0].text.utf8.elementsEqual(text.utf8),
                   taskTurns[previous][1].text.utf8.elementsEqual(answer.text.utf8),
                   Self.reportQuestion(text, repeatedPromptReply: answer.text) {
                    omitted.formUnion(taskTurns[previous].map(\.id))
                }
                lastQuestion = i
                lastReport = nil
                continue
            }
            guard query.score(answer.text) > 0 else { continue }
            lastQuestion = nil
            guard let anchor, let key = payload(answer.text, to: text, after: anchor) else {
                lastReport = nil
                continue
            }
            if let previous = lastReport, key.covers(previous.value) {
                let prior = taskTurns[previous.index]
                // Different checks can independently yield the same answer.
                let poll = Self.reportQuestion(text, repeatedPromptReply: answer.text)
                if prior[0].text == text {
                    if poll { omitted.formUnion(prior.map(\.id)) }
                } else {
                    let previousPoll = Self.reportQuestion(prior[0].text, repeatedPromptReply: prior[1].text)
                    // A verbatim aside on two different advice questions
                    // is still one unsupported claim. Identical answers
                    // to checks with distinct premises remain independent.
                    if prior[1].text == answer.text ? (!poll && !previousPoll) : (!poll || !previousPoll) {
                        omitted.formUnion(prior.map(\.id))
                    }
                }
            }
            lastReport = (key, i)
        }
        return omitted
    }
}
