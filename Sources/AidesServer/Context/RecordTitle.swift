import AidesCore
import Foundation

/// A literal row constraint for storage.list only. It cannot select a
/// connector, enable lookup, map business synonyms or grant another read.
struct RecordTitle: Equatable, Sendable {
    private let value: String
    private(set) var target: SourceLocation?

    init?(_ raw: String, direct: String, operations: [ComponentContextRead]) {
        guard operations.contains(where: ReadConditions.pagedList) else { return nil }
        let header = /\b(?:entry|record|item) (?:titled|with (?:the )?title)\s*|标题(?:为|是)\s*/.ignoresCase()
        guard direct.contains(header) else { return nil }
        let markers = raw.matches(of: header)
        guard markers.count == 1, let marker = markers.first else { value = ""; return }
        var tail = raw[marker.range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = tail.last, ".。!?！？".contains(last) { tail.removeLast() }
        var lists = operations.filter(ReadConditions.pagedList)
        if marker.output.hasPrefix("标题") {
            let lead = raw[..<marker.range.lowerBound]
            if let location = lead.firstMatch(of: /在\s*([^。，、；\n]{1,80}?)\s*[里中]\s*(?:查找|查[看阅询]?|读取?)\s*$/) {
                let label = location.1.trimmingCharacters(in: .whitespaces)
                lists = lists.filter { $0.hasListName(label) }
            }
            if let end = tail.firstMatch(of: /\s*的(?:记录|条目)$/) { tail.removeSubrange(end.range) }
        } else {
            // A missing source must not turn the remainder into part of
            // a title on whichever other list happened to be available.
            if let separator = tail.firstMatch(of: /\s+(?:in|from)\s+/.ignoresCase()) {
                let suffix = tail[separator.range.upperBound...].lowercased()
                lists = lists.filter { op in
                    if op.hasListName(suffix) { return true }
                    guard let place = suffix.range(of: " in ", options: .backwards) else { return false }
                    return op.hasListName(String(suffix[..<place.lowerBound]))
                }
                tail = String(tail[..<separator.range.lowerBound])
            }
        }
        if operations.contains(where: \.explicit) { lists.removeAll { !$0.explicit } }
        if lists.count == 1 { target = lists.first?.location }
        if let quote = tail.wholeMatch(of: /(?:“([^”]+)”|"([^"]+)"|「([^」]+)」)/) {
            tail = String(quote.1 ?? quote.2 ?? quote.3 ?? "")
        }
        // A compound, partial or ambiguous title must never become
        // an unfiltered read. Keep the literal's original case.
        value = tail.wholeMatch(of: /[\p{L}\p{N} _-]{1,120}/) == nil ? "" : tail
    }

    var resolved: Bool { !value.isEmpty && target != nil }

    func matches(_ input: CJ?) -> Bool {
        guard resolved else { return false }
        if input?["filter"]?["title"] == .string(value) { return true }
        return input?["where"]?.arrayValue?.contains {
            $0["field"] == .string("title") && $0["op"] == .string("eq") && $0["value"] == .string(value)
        } == true
    }

    func proof(for key: String) throws -> String {
        try TaskBasis.fingerprint([key, value])
    }
}
