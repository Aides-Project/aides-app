import AidesCore
import Foundation

/// Exact identifiers can span many ordinary turns. Keep a few verified
/// originals during the existing forward validation, without enlarging the
/// recent transcript or authorizing any new source for lookup.
struct KeyedHistory {
    private struct Hit {
        let user: Message
        let score: Int
        let tentative: Bool
    }
    private struct Segment {
        var range = 0..<Int.max
        var hits = [Hit]()
        var strength: Int { hits.map(\.score).max() ?? 0 }
    }
    private let query: HistoryQuery
    private let returning: Bool
    private var current = Segment()
    private var previous: Segment?

    init?(_ question: String) {
        guard question.utf8.count <= 1024 else { return nil }
        query = HistoryQuery(question)
        guard query.hasIdentifier, !TaskContext.historical(question),
              !TaskContext.continues(question), !TaskContext.endsScope(question) else { return nil }
        returning = question.range(of:#"回到|回头看|\b(?:back to|return to|revisit)\b"#,
                                    options:[.regularExpression,.caseInsensitive]) != nil
    }

    mutating func gap(at index: Int) {
        previous = nil
        current = Segment(range:index..<Int.max)
    }

    mutating func consider(_ user: Message, at index: Int) {
        let text = user.text
        if TaskContext.startsScope(text) {
            if returning, current.strength > 0, current.strength >= (previous?.strength ?? 0) {
                previous = Segment(range:current.range.lowerBound..<index,hits:current.hits)
            }
            current = Segment(range:index..<Int.max)
        }
        guard text.utf8.count <= 768, let score = query.identifierSupport(in:text) else { return }
        let tentative = text.contains(where: { "？?“「『\"".contains($0) }) ||
            text.range(of:#"^\s*(?:假设|如果|举例|(?:if|suppose|example|quote)\b)"#,
                       options:[.caseInsensitive,.regularExpression]) != nil
        current.hits.append(Hit(user:user,score:score,tentative:tentative))
        // A string of questions or examples must not evict the last
        // statement. A later short correction can still share only the ID.
        if current.hits.count > 3 {
            let weak = current.hits.firstIndex { $0.tentative } ??
                current.hits.firstIndex { $0.score == 0 && current.strength > 0 }
            current.hits.remove(at:weak ?? 0)
        }
    }

    private var selected: Segment {
        if let previous, previous.strength > current.strength { return previous }
        return current
    }
    var range: Range<Int> { selected.range }

    var originals: [Message] {
        let segment = selected
        return segment.hits.filter { $0.score > 0 || segment.strength == 0 }.map(\.user)
    }
}
