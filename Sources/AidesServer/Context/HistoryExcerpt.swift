import AidesCore
import Foundation

/// Non-textual, zero-based Character offsets into one checked original.
/// Checkpoints contain only these offsets and the existing evidence digest.
struct HistoryExcerpt: Sendable {
    let message: Message
    let location: SourceLocation
    let text: String
    let preview: String
    private let focus: Int
    private static let closingLimit = 64
    private let closing: Range<Int>?

    static func label(for message: Message, partial: Bool, dated: Bool) -> String {
        var label = message.role == .user ? "Earlier user" : "Earlier assistant proposal (unverified)"
        if partial { label += " excerpt" }
        if dated { label += " · message " + message.createdAt.ISO8601Format().prefix(10) + " UTC" }
        return label
    }

    init(_ message: Message, version: Int, query: HistoryQuery) {
        let chars = Array(message.text)
        let match = Self.locate(chars, query: query)
        self.init(message, version: version, chars: chars, ranges: match.ranges, focus: match.focus)
    }

    private init(_ message: Message, version: Int, chars: [Character], ranges: [Range<Int>], focus: Int) {
        let spans = ranges.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ",")
        self.message = message
        self.focus = focus
        closing = ranges.count == 2 && ranges[0].contains(focus) && ranges[1].count <= Self.closingLimit
            ? ranges[1] : nil
        location = .init(message.id, version: version, position: "chars/\(focus)/\(spans)")
        text = Self.render(chars, ranges)
        let range = ranges.first(where: { $0.contains(focus) }) ?? 0..<chars.count
        preview = Self.render(chars, [Self.around(focus, in: range, limit: 96)])
    }

    func expanded() -> Self {
        let chars = Array(message.text)
        let range = Self.around(focus, in: 0..<chars.count, limit: 3996)
        if let closing, closing.upperBound > range.upperBound {
            // Reading more must not discard a previously supplied qualification.
            let head = range.lowerBound..<(range.upperBound - closing.count - 3)
            return Self(message, version: location.version, chars: chars, ranges: [head, closing], focus: focus)
        }
        return Self(message, version: location.version, chars: chars, ranges: [range], focus: focus)
    }

    init?(restoring message: Message, version: Int, at saved: SourceLocation) {
        let parts = saved.position.split(separator: "/")
        guard message.id == saved.id, version == saved.version, parts.count == 3, parts[0] == "chars",
              let focus = Int(parts[1]), saved.position.utf8.count <= 160 else { return nil }
        let chars = Array(message.text)
        var ranges = [Range<Int>]()
        for raw in parts[2].split(separator: ",") {
            let pair = raw.split(separator: "-")
            guard pair.count == 2, let a = Int(pair[0]), let b = Int(pair[1]),
                  a >= (ranges.last?.upperBound ?? 0), b <= chars.count, a < b else { return nil }
            ranges.append(a..<b)
        }
        guard ranges.count <= 4, ranges.contains(where: { $0.contains(focus) }),
              ranges.reduce(0, { $0 + $1.count }) <= 4000 else { return nil }
        self.init(message, version: version, chars: chars, ranges: ranges, focus: focus)
        guard location == saved else { return nil }
    }

    private static func render(_ chars: [Character], _ ranges: [Range<Int>]) -> String {
        var text = ""
        var previous = 0
        for range in ranges {
            if previous < range.lowerBound { text += previous == 0 ? "… " : "\n…\n" }
            text += String(chars[range])
            previous = range.upperBound
        }
        if previous < chars.count { text += " …" }
        return text
    }

    private static func around(_ focus: Int, in range: Range<Int>, limit: Int) -> Range<Int> {
        let start = max(range.lowerBound, min(focus - limit / 2, range.upperBound - limit))
        return start..<min(start + limit, range.upperBound)
    }

    private static func locate(_ chars: [Character], query: HistoryQuery) -> (ranges: [Range<Int>], focus: Int) {
        if chars.count <= 96 { return ([0..<chars.count], chars.count / 2) }
        var pieces = [Range<Int>]()
        var start = 0
        for i in chars.indices {
            let c = chars[i]
            if c.isNewline || "。！？!?".contains(c) ||
                (c == "." && i + 1 < chars.count && chars[i + 1].isWhitespace) {
                pieces.append(start..<(i + 1))
                start = i + 1
            }
        }
        if start < chars.count { pieces.append(start..<chars.count) }
        var best = 0
        var score = 0
        var other: Int?
        var second = 0
        for (i, range) in pieces.enumerated() {
            let value = query.score(String(chars[range]))
            if value > score {
                second = score
                other = best
                best = i
                score = value
            } else if value > second {
                other = i
                second = value
            }
        }
        guard !pieces.isEmpty else { return ([0..<chars.count], 0) }
        let hit = pieces[best]
        var focus = hit.lowerBound + hit.count / 2
        if hit.count > 96 {
            // A single unpunctuated line may be many thousands of characters.
            // Overlapping fixed windows locate the match without splitting emoji.
            var peak = 0
            for i in stride(from: hit.lowerBound, to: hit.upperBound, by: 40) {
                let end = min(i + 92, hit.upperBound)
                let value = query.score(String(chars[i..<end]))
                if value > peak { peak = value; focus = i + (end - i) / 2 }
            }
        }
        if chars.count <= 350 { return ([0..<chars.count], focus) }
        if hit.count > 342 {
            let span = around(focus, in: hit, limit: 342)
            guard score > 0, span.lowerBound == hit.lowerBound else { return ([span], focus) }
            // A leading match can be qualified at the end of this same
            // sentence. Cite both edges separately within the original limit.
            let opening = span.lowerBound..<(span.upperBound - closingLimit)
            let closing = (hit.upperBound - closingLimit)..<hit.upperBound
            return ([opening, closing], focus)
        }
        var keep: Set<Int> = [best]
        var space = 342 - hit.count
        func take(_ i: Int) {
            guard pieces.indices.contains(i), !keep.contains(i), pieces[i].count <= space else { return }
            space -= pieces[i].count
            keep.insert(i)
        }
        // A row needs its own table's header. Never use a header from a
        // different paragraph merely because it contains the same symbol.
        if let delimiter = chars[hit].first(where: { $0 == "|" || $0 == "\t" }) {
            var header = best
            while header > 0 && chars[pieces[header - 1]].contains(delimiter) { header -= 1 }
            take(header)
        }
        if let other, second > 0, chars[hit] != chars[pieces[other]] { take(other) }
        take(best + 1)
        take(best - 1)
        var ranges = [Range<Int>]()
        for i in keep.sorted() {
            let r = pieces[i]
            if let last = ranges.last, last.upperBound == r.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<r.upperBound
            } else { ranges.append(r) }
        }
        return (ranges, focus)
    }
}
