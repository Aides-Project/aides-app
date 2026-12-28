import AidesCore
import Foundation

/// Exact identifiers can span many ordinary turns. Keep a few verified
/// originals during the existing forward validation, without enlarging the
/// recent transcript or authorizing any new source for lookup.
struct KeyedHistory {
    private struct Hit {
        let user: Message
        let position: Int
        let score: Int
        let named: Bool
        let tentative: Bool
        let linkedEdit: Bool
    }
    private struct Segment {
        var range = 0..<Int.max
        var hits = [Hit]()
        // A question or a quoted example cannot win a return to a
        // previous topic by copying the whole subject and field verbatim.
        var strength: Int {
            hits.lazy.filter { !$0.tentative }.map { $0.named ? Int.max : $0.score }.max() ?? 0
        }
    }
    private let query: HistoryQuery
    private let returning: Bool
    private let topic: HistoryQuery?
    private var requestsOwnWords = false
    private(set) var beforeAttachment: Message?
    private var current = Segment()
    private var previous: Segment?

    init?(_ question: String) {
        guard question.utf8.count <= 1024 else { return nil }
        query = HistoryQuery(question)
        guard query.hasIdentifier, !TaskContext.historical(question),
              !TaskContext.continues(question), !TaskContext.endsScope(question) else { return nil }
        let direct = RecallPolicy.direct(question)
        let marker = direct.range(of:#"回到|回头看|\b(?:back to|return to|revisit)\b"#,
                                  options:[.regularExpression,.caseInsensitive])
        returning = marker != nil
        topic = marker.flatMap { part in
            let name = direct[part.upperBound...].prefix { !".。,，!！:：?？\n".contains($0) }
            let query = HistoryQuery(String(name))
            // A code alone does not identify a topic. If the user also
            // names the subject, require the complete phrase's terms.
            return query.namesSubject ? query : nil
        }
        requestsOwnWords = marker?.lowerBound == direct.startIndex && direct == question &&
            query.identifiers.count == 1 && topic?.identifiers == query.identifiers &&
            !TaskContext.hasChoice(question) && !TaskContext.asksCurrent(question) &&
            direct.lowercased().contains(/我的?(?:留言|消息|原话)|\b(?:my (?:own )?(?:message|words)|what did i (?:say|write))\b/)
    }

    mutating func gap(at index: Int, attachment: Bool = false) {
        // The gap still ends the segment. A request for one's own words
        // can identify the single statement directly before a file, never
        // the file or an answer about the present state of the object.
        beforeAttachment = nil
        if attachment, requestsOwnWords, previous == nil, current.hits.count == 1,
           let hit = current.hits.first, hit.position == index - 4, hit.named, !hit.tentative,
           hit.user.text.utf8.count <= 512, RecallPolicy.direct(hit.user.text) == hit.user.text {
            beforeAttachment = hit.user
        }
        previous = nil
        current = Segment(range:index..<Int.max)
    }

    /// A language switch can leave only the exact key in common. Keep a
    /// short, explicit replacement with its stronger anchor, not as a new
    /// subject match. The two originals stay separate and in source order.
    private func linksEdit(_ text: String) -> Bool {
        guard text.utf8.count <= 240, !text.contains(where: { $0.isNewline || "‘’'\u{60}>".contains($0) }),
              let anchor = current.hits.last(where: { $0.score > 0 && !$0.tentative }) else { return false }
        func ideographic(_ value: String) -> Bool {
            value.unicodeScalars.contains { $0.properties.isIdeographic }
        }
        let cjk = ideographic(text)
        guard cjk != ideographic(anchor.user.text) else { return false }
        let change = cjk ? #"(?:改[成为用]|更正为|变更为|换成)"# :
            #"^\s*(?:please\s+)?(?:move|change|switch|set|replace|update)\s+[\w-]+\s+(?:to|with)\b"#
        guard let marker = text.range(of: change, options: [.regularExpression, .caseInsensitive]),
              !text[..<marker.lowerBound].contains(where: { ":：,，;；.。".contains($0) }),
              text[marker.upperBound...].contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        var matches = [String]()
        _ = query.score(String(text[..<marker.upperBound]), matches: &matches)
        guard matches.count == 1, let key = matches.first else { return false }
        return HistoryQuery(key).identifierSupport(in: anchor.user.text) != nil
    }

    mutating func consider(_ user: Message, at index: Int) {
        let text = user.text
        if beforeAttachment != nil,
           index - current.range.lowerBound >= 2 * TaskContext.nearbyTurns || text.utf8.count > 768 ||
           topic?.score(text) != 0 || TaskContext.startsScope(text) || TaskContext.amendment(text) ||
           DecisionResponse(text) != nil {
            beforeAttachment = nil
        }
        if TaskContext.startsScope(text) {
            // Withdrawing one identified edit is not the same as
            // cancelling the task. A missing edit still breaks the scope.
            if case .undo(let count)? = DecisionResponse(text), current.hits.last?.position == index - 2,
               let versions = versions(current.hits), versions.count > count { return }
            if returning, current.strength > 0, current.strength >= (previous?.strength ?? 0) {
                previous = Segment(range:current.range.lowerBound..<index,hits:current.hits)
            }
            current = Segment(range:index..<Int.max)
        }
        guard text.utf8.count <= 768, let score = query.identifierSupport(in:text) else { return }
        let direct = RecallPolicy.direct(text)
        let tentative = text.contains(where: { "？?“「『\"".contains($0) }) ||
            (direct != text && query.identifierSupport(in:direct) == nil) ||
            text.range(of:#"^\s*(?:假设|如果|举例|(?:if|suppose|example|quote)\b)"#,
                       options:[.caseInsensitive,.regularExpression]) != nil
        let linked = score == 0 && !tentative && linksEdit(text)
        var shared = [String]()
        if !tentative { _ = topic?.score(direct, matches: &shared) }
        let named = topic.map { Set($0.searchTerms).isSubset(of:shared) } ?? false
        current.hits.append(Hit(user:user,position:index,score:score,named:named,tentative:tentative,linkedEdit:linked))
        // A string of questions or examples must not evict the last
        // statement. A later short correction can still share only the ID.
        if current.hits.count > 3 {
            let weak = current.hits.firstIndex { $0.tentative } ??
                current.hits.firstIndex { $0.score == 0 && !$0.linkedEdit && current.strength > 0 }
            // Do not leave a linked edit without its preceding anchor.
            current.hits.remove(at:weak ?? (current.hits[1].linkedEdit ? 1 : 0))
        }
    }

    private var selected: Segment {
        if let previous, previous.strength > current.strength { return previous }
        return current
    }
    var range: Range<Int> { selected.range }
    var lastMention: UUID? { selected.hits.count >= 2 ? selected.hits.last?.user.id : nil }

    var originals: [Message] {
        let segment = selected
        return segment.hits.filter { $0.score > 0 || $0.linkedEdit || segment.strength == 0 }.map(\.user)
    }
}

extension KeyedHistory {
    /// Two user statements identify the same object on either side
    /// of a single short turn. A shared code by itself is insufficient.
    func framesEdit(_ first: UUID, _ last: UUID) -> Bool {
        let hits = selected.hits
        guard query.identifiers.count == 1, hits.count == 2, hits[0].user.id == first,
              hits[1].user.id == last, hits[1].position == hits[0].position + 4,
              hits.allSatisfy({ !$0.tentative && RecallPolicy.direct($0.user.text) == $0.user.text })
        else { return false }
        var common = Set(query.searchTerms).subtracting(query.identifiers)
        for hit in hits {
            var words = [String]()
            _ = query.score(hit.user.text, matches: &words)
            common.formIntersection(words)
        }
        return common.count >= 2
    }

    /// An omitted subject in an undo can refer only to consecutive direct
    /// edits of the same identifier, never to an arbitrary matching mention.
    func consecutiveVersions(in prior: ArraySlice<[Message]>) -> [Message]? {
        let hits = selected.hits
        guard prior.suffix(hits.count).map({ $0[0].id }) == hits.map(\.user.id) else { return nil }
        return versions(hits)
    }

    /// Two identifiers establish a link, not a previous choice. Only a
    /// direct assignment with no extra qualifiers names a rollback target.
    /// Otherwise the original constraint or description stays unlabeled.
    func statesInitialValue(_ text: String, for question: String) -> Bool {
        let line = text.lowercased()
        guard let declaration = line.wholeMatch(of: /(?:([a-z-]+) )?([a-z0-9-]+)(?: is | (?:uses|has) (?:([a-z-]+) )?|\s*(?:的?(\p{Han}{1,12}))?(?:是|为|采用|使用)\s*)([a-z0-9-]+)[.。]?/),
              query.identifiers.contains(String(declaration.2)),
              declaration.2 != declaration.5,
              HistoryQuery(line).identifiers.contains(String(declaration.5)) else { return false }
        if let field = declaration.4, !question.contains(String(field)) { return false }
        let subject = query.searchTerms
        return [declaration.1, declaration.3].compactMap { $0 }.allSatisfy { subject.contains(String($0)) }
    }

    private func versions(_ hits: [Hit]) -> [Message]? {
        guard query.identifiers.count == 1, hits.count >= 2,
              zip(hits, hits.dropFirst()).allSatisfy({ $0.position + 2 == $1.position }),
              hits.allSatisfy({ !$0.tentative && RecallPolicy.direct($0.user.text) == $0.user.text }),
              let first = hits.first, first.score > 0, HistoryQuery(first.user.text).identifiers.count == 2,
              first.user.text.wholeMatch(of: /[\p{L}0-9 -]{1,128}[.。]?/) != nil,
              !first.user.text.lowercased().contains(/如果|假设|\b(?:if|unless|when)\b/)
        else { return nil }
        for hit in hits.dropFirst() {
            let text = hit.user.text.lowercased()
            guard let change = text.wholeMatch(of: /([a-z0-9-]+)\s*(?:改[成用为]|换成|更正为)\s*([a-z0-9-]+)[.。]?|(?:change|set|update) ([a-z0-9-]+) to ([a-z0-9-]+)[.。]?/),
                  let key = change.1 ?? change.3, query.identifiers.contains(String(key)),
                  HistoryQuery(text).identifiers.count == 2 else { return nil }
        }
        return hits.map(\.user)
    }
}
