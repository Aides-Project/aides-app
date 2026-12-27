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

    /// A model can mention the same unsupported identifier while answering
    /// several tangential questions. For a question about a user statement,
    /// keep its latest mention in that run, including the question that led
    /// to it. This never decides whether the user accepted the proposal.
    func repeatedReports(for question: String) -> Set<UUID> {
        guard !previousUnavailable, keyed == nil, taskTurns.count >= 3, question.utf8.count <= 512,
              let end = question.firstIndex(where: { "?？".contains($0) }) else { return [] }
        func asks(_ text: String) -> Bool { text.last == "?" || text.last == "？" }
        func numbered(_ text: String) -> Bool { text.utf8.contains { (48...57).contains($0) } }
        let possible = taskTurns.lazy.filter {
            $0[0].text.utf8.count <= 240 && asks($0[0].text) && $0[1].text.utf8.count <= 768 && numbered($0[1].text)
        }
        guard possible.prefix(2).count == 2 else { return [] }
        let query = HistoryQuery(String(question[..<end]))
        guard !query.hasIdentifier, query.namesSubject else { return [] }

        // Preserve case and punctuation. A second number, a quoted example,
        // or negative wording makes the alleged repetition ambiguous.
        func value(_ text: String) -> Substring? {
            let tokens = text.split { !$0.isASCII || !$0.isLetter && !$0.isNumber && $0 != "-" }
            let values = tokens.filter { $0.contains(where: \.isNumber) }
            guard values.count == 1, let item = values.first, item.contains(where: \.isLetter),
                  !text.lowercased().contains(/不|未|勿|并非|禁止|\b(?:not|never|no|without)\b|n['’]t\b/),
                  RecallPolicy.direct(text) == text else { return nil }
            return item
        }

        func overlap(_ text: String) -> Set<String> {
            var terms = [String]()
            _ = query.score(text, matches: &terms)
            return Set(terms)
        }

        var source: ReportSource?
        var anchor: (key: Substring, terms: Set<String>)?
        var latest = [Substring: Int]()
        var omitted = Set<UUID>()
        for i in taskTurns.indices {
            let user = taskTurns[i][0], answer = taskTurns[i][1]
            let origin = localPairs[user.id]?.reportSource
            if source != origin {
                source = origin
                latest.removeAll()
                anchor = nil
            }
            guard origin != nil else { continue }
            let text = user.text
            // A statement, new condition, quoted request or changed scope
            // always ends the group. Do not discard decisions between echoes.
            guard text.utf8.count <= 240, asks(text), !numbered(text),
                  !text.dropLast().contains(where: { ".。!！?？:：\n".contains($0) }),
                  RecallPolicy.direct(text) == text, !TaskContext.startsScope(text) else {
                latest.removeAll()
                anchor = nil
                if text.utf8.count <= 512, !text.contains(where: { "?？".contains($0) }),
                   numbered(text), let key = value(text) {
                    anchor = (key, overlap(text))
                }
                continue
            }
            guard let anchor, answer.text.utf8.count <= 768, numbered(answer.text),
                  let key = value(answer.text), key != anchor.key,
                  query.score(text) == 0 else { continue }
            let shared = anchor.terms.intersection(overlap(answer.text))
            guard shared.count >= 2 || shared.contains(where: { $0.count >= 5 }) else { continue }
            if let prior = latest.updateValue(i, forKey: key) {
                omitted.formUnion(taskTurns[prior].map(\.id))
            }
        }
        return omitted
    }
}
