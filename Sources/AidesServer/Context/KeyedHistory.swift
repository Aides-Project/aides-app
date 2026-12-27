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
        let linkedEdit: Bool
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
        let linked = score == 0 && !tentative && linksEdit(text)
        current.hits.append(Hit(user:user,score:score,tentative:tentative,linkedEdit:linked))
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

    var originals: [Message] {
        let segment = selected
        return segment.hits.filter { $0.score > 0 || $0.linkedEdit || segment.strength == 0 }.map(\.user)
    }
}
