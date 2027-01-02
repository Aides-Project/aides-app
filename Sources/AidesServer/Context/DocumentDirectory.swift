import Foundation

extension WorkingDocument {
    // A document change ID alone cannot detect a withdrawal or a shifted
    // ordinal. Keep the exact bindings in the plan, never in the prompt.
    struct Slot: Equatable, Sendable {
        let source: Source
        let summary: UUID?
    }

    var slots: [Slot] {
        pairs.map { Slot(source: $0.source, summary: active[$0.reply.id]?.call) }
    }

    var readable: String {
        guard !pairs.isEmpty else { return "" }
        return "Readable: t1…t\(pairs.count) (oldest first, eligible exchanges only, gaps possible)."
    }

    /// Scope is the t directory only. A tool hit does not mean that an
    /// original was opened, and a prior read is not a promise of retention.
    func progress(earlier: [Source: IndexSet], here: [Fragment], compact: Bool = false) -> String {
        var originals = [Source: IndexSet]()
        var notes = Set<Source>()
        for part in here {
            if part.change == nil {
                originals[part.source, default: IndexSet()].insert(integersIn: part.start..<part.end)
            } else {
                notes.insert(part.source)
            }
        }

        var saved = IndexSet(), loaded = IndexSet(), absent = IndexSet()
        var prior = Coverage(), current = Coverage()
        for (index, pair) in pairs.enumerated() {
            let id = index + 1, key = pair.source
            if active[key.reply] != nil { saved.insert(id) }
            if notes.contains(key) { loaded.insert(id) }
            else if originals[key] == nil { absent.insert(id) }
            if let ranges = earlier[key] { prior.add(id, ranges, pair) }
            if let ranges = originals[key] { current.add(id, ranges, pair) }
        }
        if compact {
            return "Document status (UTF-8): \(saved.count) summarized, \(prior.count) opened earlier, \(current.count) originals here (including parts), \(loaded.count) summaries here, \(absent.count) not here. Detail omitted for space. Each listed ID is readable by offset."
        }
        return "Document status (UTF-8): Summarized=\(Self.ids(saved)); Opened earlier=\(prior.text); Originals here=\(current.text); Summaries here=\(Self.ids(loaded)); Not here=\(Self.ids(absent))."
    }

    private static func ids(_ values: IndexSet) -> String {
        if values.isEmpty { return "-" }
        return values.rangeView.map { range in
            range.count == 1 ? "t\(range.lowerBound)" : "t\(range.lowerBound)-t\(range.upperBound - 1)"
        }.joined(separator: ",")
    }

    private struct Coverage {
        var complete = IndexSet()
        var parts = [String]()
        var count: Int { complete.count + parts.count }

        mutating func add(_ id: Int, _ ranges: IndexSet, _ pair: Pair) {
            let size = pair.original.utf8.count
            if ranges.contains(integersIn: 0..<size) {
                complete.insert(id)
            } else {
                let spans = ranges.rangeView.map { "\($0.lowerBound)..<\($0.upperBound)" }.joined(separator: ",")
                parts.append("t\(id)[\(spans)/\(size)]")
            }
        }

        var text: String {
            if parts.isEmpty { return WorkingDocument.ids(complete) }
            return (complete.isEmpty ? "" : WorkingDocument.ids(complete) + ",") + parts.joined(separator: ",")
        }
    }
}
