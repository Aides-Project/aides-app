import AidesCore
import Foundation
import NaturalLanguage
import Synchronization
import Translation

/// A query-side hint for the final local reply. Only original source IDs
/// survive the search. No translated text, tool handles or permissions.
enum LocalHistoryHint {
    private static let busy = Mutex(false)

    /// A distant standalone statement has no verified adjacency to the
    /// current question. Require several distinct terms in the same original.
    /// Fall back to the short-range search if no distant hit is anchored.
    static func revisions(_ question: String, in history: ChatHistory) async throws -> [Message]? {
        guard !history.revisionOriginals.isEmpty,
              question.utf8.count <= 512,
              !TaskContext.continues(question), !TaskContext.historical(question),
              !TaskContext.hasChoice(question), !TaskContext.startsScope(question),
              CloudBoundary.classify(question) == .ordinary else { return nil }
        let subject = String(question.prefix { !"?？".contains($0) })
        let query = HistoryQuery(subject)
        guard !query.hasIdentifier, query.searchTerms.count >= 3 else { return nil }
        let originals = history.revisionOriginals
        let nearby = Set(history.taskTurns.suffix(TaskContext.nearbyTurns).map { $0[0].id })
        func distant(_ message: Message) -> Bool {
            !nearby.contains(message.id) && history.localPairs[message.id]?.derived == true
        }
        guard originals.contains(where: distant) else { return nil }

        func matches(_ query: HistoryQuery, in input: [Message], translated: Bool = false) -> [Message] {
            var scored = [(user: Message, score: Int)]()
            let repeated = RecallPolicy.direct(subject).lowercased()
            for user in input {
                var text = RecallPolicy.direct(user.text)
                // The same question can be useful for finding its answer,
                // but it is not a competing statement of the answer.
                if let stop = text.firstIndex(where: { "?？".contains($0) }),
                   text[..<stop].lowercased() == repeated {
                    text = String(text[text.index(after:stop)...])
                }
                var terms = [String]()
                let score = query.score(text, matches: &terms)
                guard score >= 6, translated || terms.count >= 3 else { continue }
                // A statement about one field may mention another only
                // in passing. Prefer hits that occur in the same clause.
                var together = 0
                for clause in text.split(whereSeparator: { ".!?,。！？，\n".contains($0) }) {
                    var hits = [String]()
                    let weight = query.score(String(clause), matches:&hits)
                    if hits.count >= 3 || (!translated && hits.count >= 2) ||
                        (translated && hits.filter({ $0.count >= 4 }).count >= 2) {
                        together = max(together,weight)
                    }
                }
                if together > 0 { scored.append((user,score + together)) }
            }
            guard let best = scored.max(by: { $0.score < $1.score }) else { return [] }
            // Preserve time order among comparable statements. Do not let
            // repetition of the common subject evict a distinctive field.
            let comparable = scored.filter { $0.score * 3 >= best.score * 2 ||
                ($0.score >= 16 && $0.score * 2 >= best.score)
            }
            return comparable.sorted { $0.score > $1.score }.prefix(3).map(\.user)
        }
        var chosen = matches(query, in: originals)
        guard chosen.contains(where: distant) else { return nil }
        let chinese = hasHan(subject)
        let foreign = originals.filter { hasHan($0.text) != chinese && !chosen.contains($0) }
        if let end = question.firstIndex(where: { "?？".contains($0) }),
           (chosen.count > 1 || originals.contains(where: { $0.id != chosen[0].id && query.score($0.text) >= 10 })),
           foreign.contains(where: distant),
           NLLanguageRecognizer.dominantLanguage(for:subject) == (chinese ? .simplifiedChinese : .english),
           #available(macOS 26, *) {
            if let hint = try await translate(String(question[...end]), chinese: chinese) {
                let translated = HistoryQuery(expanded(hint, using: chinese ? NLTagger(tagSchemes:[.lemma]) : nil))
                if !translated.hasIdentifier {
                    chosen += matches(translated, in: foreign, translated:true).prefix(2)
                }
            }
        }
        return chosen
    }

    /// A translation for already present turns can only affect their order
    /// under pressure. Ignore exchanges the fitter can discard first, but
    /// still count the latest pair and the competing user decisions.
    static func recentCompetition(_ recent: [Message]) -> Bool {
        guard recent.count > 16, recent.count.isMultiple(of:2) else { return false }
        let optional = TaskContext.longAnswers(recent)
        var bytes = 0
        for i in stride(from:0,to:recent.count,by:2) where !optional.contains(recent[i].id) {
            bytes += recent[i].text.utf8.count + recent[i+1].text.utf8.count
            if bytes > 2500 { return true }
        }
        return false
    }

    static func candidates(_ question: String, history: ChatHistory) async throws -> [UUID]? {
        // A recent pair can still be evicted by the actual template. Reuse
        // the same bounded local hint to prioritize its IDs when under pressure.
        let pressure = history.earlier.isEmpty && recentCompetition(history.recent)
        guard question.utf8.count <= 512, pressure || !history.earlier.isEmpty || history.taskTurns.count * 2 > history.recent.count,
              !history.previousUnavailable, !HistoryQuery(question).hasIdentifier,
              question.contains(where: { $0 == "?" || $0 == "？" }) || TaskContext.recalls(question),
              !TaskContext.continues(question), !TaskContext.endsScope(question),
              !TaskContext.hasChoice(question), CloudBoundary.classify(question) == .ordinary else { return [] }
        let subject = String(question.prefix { $0 != "?" && $0 != "？" })
        guard subject.count >= 4 else { return [] }
        let chinese = hasHan(subject)
        let match = HistoryQuery(subject)
        let recent = Set(history.recent.map(\.id))
        var originals = [Message]()
        var isolated = Set<UUID>()
        var space = TaskContext.nearbyUserBytes
        var remaining = TaskContext.nearbyTurns
        for turn in history.taskTurns.suffix(TaskContext.nearbyTurns).reversed() {
            let user = turn[0], answer = turn[1]
            space -= user.text.utf8.count
            guard space >= 0, !TaskContext.endsScope(user.text) else { remaining = 0; break }
            remaining -= 1
            guard user.text.utf8.count <= 512, answer.text.utf8.count <= 768,
                  history.localPairs[user.id]?.derived == false,
                  !history.restrictedIDs.contains(user.id) else { continue }
            if hasHan(user.text) == chinese {
                // A quote is not evidence of the user's own choice.
                var words = [String]()
                _ = match.score(user.text,matches:&words)
                if match.coversSubject(words), !user.text.contains(where: { "“「『\">".contains($0) }) { return [] }
            } else if pressure || !recent.contains(user.id) {
                originals.append(user)
            }
        }
        // A gap severs adjacency. A self-contained question may still
        // locate a named ordinary user original from the same search
        // catalog. Never cross the gap to infer a choice or paired answer.
        if remaining > 0, originals.isEmpty, !TaskContext.recalls(question),
           let first = history.taskTurns.first?.first, let boundary = history.order[first.id] {
            for user in history.earlier.suffix(48).reversed() where user.role == .user {
                guard let order = history.order[user.id], order < boundary else { continue }
                guard remaining > 0, !TaskContext.startsScope(user.text) else { break }
                remaining -= 1
                space -= user.text.utf8.count
                guard space >= 0 else { break }
                guard user.text.utf8.count <= 512, history.localPairs[user.id]?.derived == false,
                      !history.restrictedIDs.contains(user.id), hasHan(user.text) != chinese else { continue }
                isolated.insert(user.id)
                originals.append(user)
            }
        }
        // A relevant original can be earlier than the translation probe's
        // short candidate tail and still be in recent. No translation then.
        if pressure, !originals.isEmpty,
           !TaskContext.recentEvidence(question,recent:history.recent,related:[]).isEmpty { return [] }
        guard !originals.isEmpty, NLLanguageRecognizer.dominantLanguage(for:subject) ==
                (chinese ? .simplifiedChinese : .english) else { return [] }
        guard #available(macOS 26, *), let hint = try await translate(subject,chinese:chinese) else { return nil }
        return ranked(hint, originals:originals, isolated:isolated)
    }

    private static func hasHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    static func ranked(_ hint: String, originals: [Message], isolated: Set<UUID> = []) -> [UUID] {
        let match = HistoryQuery(hint)
        guard !match.hasIdentifier else { return [] }
        // Only add inflections of ordinary English words. Never stem
        // identifiers, change the original, or infer a choice from a lemma.
        let tagger = hasHan(hint) ? nil : NLTagger(tagSchemes:[.lemma])
        let query = HistoryQuery(expanded(hint, using:tagger))
        var hits = [(index:Int, score:Int, words:Set<String>)]()
        for (i, user) in originals.enumerated() {
            var words = [String]()
            let score = query.score(expanded(user.text, using:tagger),matches:&words)
            if isolated.contains(user.id), !query.coversSubject(words) { continue }
            if score >= 2 {
                let subject = words.filter { $0.count >= 4 || !$0.allSatisfy(\.isASCII) }
                hits.append((i,score,Set(subject)))
            }
        }
        hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        guard let best = hits.first else { return [] }
        // When at least three statements compete, a partial match on
        // each side of a shared subject need not displace their intersection.
        if hits.count >= 3, best.words.count >= 3,
           hits.dropFirst().allSatisfy({ $0.words.isStrictSubset(of:best.words) }),
           hits.dropFirst().reduce(into:Set<String>(),{ $0.formUnion($1.words) }) == best.words {
            return [originals[best.index].id]
        }
        return hits.prefix(2).map { originals[$0.index].id }
    }

    private static func expanded(_ text: String, using tagger: NLTagger?) -> String {
        guard let tagger else { return text }
        tagger.string = text
        var result = text
        tagger.enumerateTags(in:text.startIndex..<text.endIndex,unit:.word,scheme:.lemma,
                             options:[.omitWhitespace,.omitPunctuation]) { tag, range in
            if let lemma = tag?.rawValue, lemma.count >= 4, lemma != text[range],
               text[range].allSatisfy({ $0.isASCII && $0.isLetter }) { result += " " + lemma }
            return true
        }
        return result
    }

    /// No prepare/download API. The isolated task holds only this short
    /// question. A delayed native completion cannot reach a later request.
    @available(macOS 26, *)
    private static func translate(_ question: String, chinese: Bool) async throws -> String? {
        try Task.checkCancellation()
        guard busy.withLock({ taken in
            guard !taken else { return false }
            taken = true
            return true
        }) else { return nil }
        let (stream, result) = AsyncStream<String>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let operation = Task {
            defer {
                busy.withLock { $0 = false }
                result.finish()
            }
            let source = Locale.Language(identifier:chinese ? "zh-Hans" : "en")
            let target = Locale.Language(identifier:chinese ? "en" : "zh-Hans")
            guard await LanguageAvailability().status(from:source,to:target) == .installed,
                  !Task.isCancelled else { return }
            let session = TranslationSession(installedSource:source,target:target)
            guard let text = try? await session.translate(question).targetText,
                  !text.isEmpty, text.utf8.count <= 1024, !Task.isCancelled else { return }
            result.yield(text)
        }
        let timer = Task {
            try await Task.sleep(for:.milliseconds(1200))
            result.finish()
        }
        defer { timer.cancel(); operation.cancel() }
        var iterator = stream.makeAsyncIterator()
        let text = await iterator.next()
        try Task.checkCancellation()
        return text
    }
}

extension ChatHistory {
    // Link only the two most recent compact originals in the same scope.
    // An assistant can describe a proposal, never supply a new identifier
    // on its own. The selection still has to be relevant independently.
    static func proposal(for question: String, originals: [Message], turns: ArraySlice<[Message]>,
                         grants: [UUID: LocalPair]) -> (Message, Message, UUID)? {
        guard originals.count >= 2 else { return nil }
        let decision = originals[0], request = originals[1]
        guard let prior = grants[request.id], let selected = grants[decision.id],
              turns.indices.contains(prior.slot), turns.indices.contains(selected.slot),
              (1...6).contains(selected.slot - prior.slot),
              decision.text.lowercased().contains(/(?:^|[.。!！])\s*(?:(?:我|我们)?(?:采纳|接受)你的建议|(?:let['’]s go with|(?:i|we) (?:accept|adopt)) your (?:suggestion|recommendation|proposal)\b)/),
              RecallPolicy.direct(decision.text) == decision.text,
              RecallPolicy.direct(request.text) == request.text,
              !TaskContext.historical(question) else { return nil }
        let answer = turns[prior.slot][1]
        guard TaskContext.adjacentResponse(answer, reply: decision),
              RecallPolicy.direct(answer.text) == answer.text else { return nil }
        let keys = HistoryQuery(request.text).identifiers
        guard keys.count == 1, HistoryQuery(answer.text).identifiers == keys else { return nil }
        let query = HistoryQuery(String(question.prefix { !"?？".contains($0) }))
        var asked = [String](), proposed = [String]()
        _ = query.score(request.text, matches: &asked)
        _ = query.score(answer.text, matches: &proposed)
        guard proposed.count >= 3, Set(asked).intersection(proposed).count >= 2,
              turns.endIndex - prior.slot <= TaskContext.limit else { return nil }
        // A long answer may have taken an intervening revision out of
        // the compact pool. Never jump over a competing reference.
        for i in (prior.slot + 1)..<turns.endIndex where i != selected.slot {
            let text = turns[i][0].text
            var hits = [String]()
            _ = query.score(text, matches: &hits)
            guard hits.count < 2, !TaskContext.amendment(text) else { return nil }
        }
        return (request, answer, decision.id)
    }

    /// The suffix already ends at a gap or revocation. Only short statements
    /// in the same task are considered, never an assistant's generated text.
    static func revisionOriginals(in tail: ArraySlice<[Message]>, localPairs: [UUID: LocalPair],
                                  restricted: Set<UUID>, topicStart: Int, question: String) -> [Message] {
        var users = [Message]()
        // A long assistant reply is never itself a revision. Its length
        // must not disqualify the user's own short statement. Keep the
        // short-pair sample and a separate bounded share for checked
        // originals whose answers drew on prior turns.
        lazy var topic = HistoryQuery(String(question.prefix { !"?？".contains($0) }))
        var compact = 0, dependent = 0
        for i in tail.indices.reversed() {
            let pair = tail[i], user = pair[0]
            // ChatHistory has already checked the current segment for
            // changes of scope while it validated these exact pairs.
            if i < topicStart, TaskContext.startsScope(user.text) {
                // A request to restore the prior version of a field
                // belongs with the edit. A task cancellation cuts the chain.
                guard user.text.utf8.count <= 512, RecallPolicy.direct(user.text) == user.text,
                      user.text.firstMatch(of: /^\s*(?:请)?撤回[^。！？\n]{1,64}[，,。]\s*恢复(?:之前|原来|上次)/) != nil
                else { break }
            }
            guard user.text.utf8.count <= 512,
                  let grant = localPairs[user.id], !grant.usesMemory,
                  grant.updatedUserText == nil, grant.updatedAssistantText == nil,
                  !restricted.contains(user.id) || grant.parents?.isEmpty == false else { continue }
            if compact < TaskContext.nearbyTurns, pair[1].text.utf8.count <= 384 {
                compact += 1
            } else if dependent < TaskContext.nearbyTurns, grant.parents?.isEmpty == false {
                // Check the user's own subject before spending a slot.
                // Repeated background tasks can also have dependent replies.
                var terms = [String]()
                guard topic.score(user.text, matches: &terms) >= 6, terms.count >= 3 else { continue }
                dependent += 1
            } else { continue }
            users.append(user)
            if compact == TaskContext.nearbyTurns && dependent == TaskContext.nearbyTurns { break }
        }
        return users
    }
}
