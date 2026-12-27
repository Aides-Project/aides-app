import AidesCore
import Foundation
import NaturalLanguage
import Synchronization
import Translation

/// A query-side hint for the final local reply. Only original source IDs
/// survive the search. No translated text, tool handles or permissions.
enum LocalHistoryHint {
    private static let busy = Mutex(false)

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
        var space = 24_000
        var remaining = 24
        for turn in history.taskTurns.suffix(24).reversed() {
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
        func expanded(_ text: String) -> String {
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
        let query = HistoryQuery(expanded(hint))
        var hits = [(index:Int, score:Int, words:Set<String>)]()
        for (i, user) in originals.enumerated() {
            var words = [String]()
            let score = query.score(expanded(user.text),matches:&words)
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
