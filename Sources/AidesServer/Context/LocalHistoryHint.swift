import AidesCore
import Foundation
import NaturalLanguage
import Synchronization
import Translation

/// A query-side hint for the final local reply. Only original source IDs
/// survive the search. No translated text, tool handles or permissions.
enum LocalHistoryHint {
    private static let busy = Mutex(false)

    static func candidates(_ question: String, history: ChatHistory) async throws -> [UUID]? {
        guard question.utf8.count <= 512, history.taskTurns.count * 2 > history.recent.count,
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
        var space = 24_000
        for turn in history.taskTurns.suffix(24).reversed() {
            let user = turn[0], answer = turn[1]
            space -= user.text.utf8.count
            guard space >= 0, !TaskContext.endsScope(user.text) else { break }
            guard user.text.utf8.count <= 512, answer.text.utf8.count <= 768,
                  history.localPairs[user.id]?.derived == false,
                  !history.restrictedIDs.contains(user.id) else { continue }
            if hasHan(user.text) == chinese {
                // A quote is not evidence of the user's own choice.
                var words = [String]()
                _ = match.score(user.text,matches:&words)
                if match.coversSubject(words), !user.text.contains(where: { "“「『\">".contains($0) }) { return [] }
            } else if !recent.contains(user.id) {
                originals.append(user)
            }
        }
        guard !originals.isEmpty, NLLanguageRecognizer.dominantLanguage(for:subject) ==
                (chinese ? .simplifiedChinese : .english) else { return [] }
        guard #available(macOS 26, *), let hint = try await translate(subject,chinese:chinese) else { return nil }
        return ranked(hint, originals:originals)
    }

    private static func hasHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    static func ranked(_ hint: String, originals: [Message]) -> [UUID] {
        let match = HistoryQuery(hint)
        guard !match.hasIdentifier else { return [] }
        var hits = [(Int,Int)]()
        for (i, user) in originals.enumerated() {
            let score = match.score(user.text)
            if score >= 2 { hits.append((i,score)) }
        }
        return hits.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            .prefix(2).map { originals[$0.0].id }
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
