import AidesCore
import Foundation

/// Only decoded on a dedicated, complete planning response. Neither historical
/// messages, read results nor the assistant reply ever enter this decoder.
struct ProjectToolProposal: Sendable {
    struct Invalid: Error {}
    let reference: String
    let kind: ProjectEditKind
    let destination: String?
    let old: String?
    let new: String?

    static func decode(_ text: String, nonce: String, offered: Set<String>) throws -> [Self] {
        guard !offered.isEmpty, text.utf8.count <= 1 << 20,
              let value = try? ComponentJSONDocument.decode(Data(text.utf8), path: "project tool", maxDepth: 3),
              value.objectValue?.count == 2, value["offer"]?.stringValue == nonce,
              let rows = value["edits"]?.arrayValue, !rows.isEmpty, rows.count <= offered.count else {
            throw Invalid()
        }
        var unused = offered
        let result = try rows.map { row in
            guard let fields = row.objectValue, fields.values.allSatisfy({ $0.stringValue != nil }),
                  let reference = row["ref"]?.stringValue, unused.remove(reference) != nil,
                  let op = row["op"]?.stringValue, let kind = ProjectEditKind(rawValue: op) else { throw Invalid() }
            let destination = row["to"]?.stringValue
            let expected: Set<String>
            switch kind {
            case .create: expected = ["ref", "op", "new"]
            case .modify: expected = ["ref", "op", "old", "new"]
            case .delete: expected = ["ref", "op"]
            case .move:
                guard let destination, unused.remove(destination) != nil else { throw Invalid() }
                expected = ["ref", "op", "to"]
            }
            guard Set(fields.keys) == expected else { throw Invalid() }
            let new = row["new"]?.stringValue
            if let new {
                guard !new.unicodeScalars.contains(where: {
                    ($0.properties.isBidiControl || $0.properties.generalCategory == .control) &&
                        ![9, 10, 13].contains($0.value)
                }) else { throw Invalid() }
            }
            return Self(reference: reference, kind: kind, destination: destination,
                        old: row["old"]?.stringValue, new: new)
        }
        // A partial or cut-off set is never an independent subset.
        guard unused.isEmpty else { throw Invalid() }
        return result
    }

    /// Literal byte matching deliberately rejects canonical Unicode aliases and
    /// overlapping occurrences. Preserve the outer bytes, BOM and line style.
    func candidate(original: String?, visible: Range<Int>? = nil) throws -> String? {
        guard kind == .modify else {
            guard (kind == .create) == (original == nil) else { throw Invalid() }
            return new
        }
        guard let original, let old, let new else { throw Invalid() }
        let bom = "\u{feff}"
        let prefix = original.utf8.starts(with: bom.utf8) ? bom : ""
        let bytes = Data(original.utf8.dropFirst(prefix.utf8.count))
        var needle = old
        var replacement = new
        if original.contains("\r\n") {
            let stripped = original.replacingOccurrences(of: "\r\n", with: "")
            if !stripped.contains("\n"), !stripped.contains("\r") {
                func crlf(_ value: String) -> String {
                    value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
                }
                needle = crlf(old)
                replacement = crlf(new)
            }
        }
        guard !replacement.utf8.starts(with: bom.utf8) else { throw Invalid() }
        if bytes.isEmpty {
            guard needle.isEmpty else { throw Invalid() }
            return prefix + replacement
        }
        let search = Data(needle.utf8)
        guard !search.isEmpty, let range = bytes.range(of: search),
              bytes.range(of: search, in: (range.lowerBound + 1)..<bytes.endIndex) == nil else { throw Invalid() }
        // A fragment can authorize a local substitution only inside the bytes
        // the model actually saw. Match uniqueness is always file-wide.
        if let visible {
            let skip = prefix.utf8.count
            guard visible.lowerBound <= range.lowerBound + skip, range.upperBound + skip <= visible.upperBound
            else { throw Invalid() }
        }
        var revised = bytes
        revised.replaceSubrange(range, with: replacement.utf8)
        // A replacement ending at EOF must preserve the existing final newline.
        if range.upperBound == bytes.endIndex {
            if bytes.last == 10, revised.last != 10, !revised.isEmpty {
                revised.append(contentsOf: bytes.suffix(2) == Data([13,10]) ? [13,10] : [10])
            } else if bytes.last != 10, revised.last == 10 {
                revised.removeLast()
                if revised.last == 13 { revised.removeLast() }
            }
        }
        guard let text = String(data: revised, encoding: .utf8) else { throw Invalid() }
        return prefix + text
    }
}
