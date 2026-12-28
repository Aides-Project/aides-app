import AidesCore
import Foundation

/// A literal row constraint for storage.list only. It cannot select a
/// connector, enable lookup, map business synonyms or grant another read.
struct RecordTitle: Equatable, Sendable {
    private let value: String

    init?(_ raw: String, direct: String, operations: [ComponentContextRead]) {
        guard operations.contains(where: ReadConditions.pagedList) else { return nil }
        let header = /\b(?:entry|record|item) (?:titled|with (?:the )?title)\s*|标题(?:为|是)\s*/.ignoresCase()
        guard direct.contains(header) else { return nil }
        let markers = raw.matches(of: header)
        guard markers.count == 1, let marker = markers.first else { value = ""; return }
        var tail = raw[marker.range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = tail.last, ".。!?！？".contains(last) { tail.removeLast() }
        if marker.output.hasPrefix("标题") {
            if let end = tail.firstMatch(of: /\s*的(?:记录|条目)$/) { tail.removeSubrange(end.range) }
        } else {
            // A preposition inside a name is not itself a field separator.
            // Strip a trailing scope only against a real connector name.
            for separator in tail.matches(of: /\s+(?:in|from)\s+/.ignoresCase()).reversed() {
                let suffix = tail[separator.range.upperBound...].lowercased()
                guard operations.contains(where: { op in
                    let scope = op.component.lowercased()
                    return !scope.isEmpty && (suffix == scope || suffix.hasPrefix(scope + " in "))
                }) else { continue }
                tail = String(tail[..<separator.range.lowerBound])
                break
            }
        }
        if let quote = tail.wholeMatch(of: /(?:“([^”]+)”|"([^"]+)"|「([^」]+)」)/) {
            tail = String(quote.1 ?? quote.2 ?? quote.3 ?? "")
        }
        // A compound, partial or ambiguous title must never become
        // an unfiltered read. Keep the literal's original case.
        value = tail.wholeMatch(of: /[\p{L}\p{N} _-]{1,120}/) == nil ? "" : tail
    }

    var resolved: Bool { !value.isEmpty }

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
