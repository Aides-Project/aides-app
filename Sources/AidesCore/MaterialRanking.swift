import Foundation

/// Lexical ordering within one explicitly selected source. Count a repeated
/// header once per section. Never treat a zero score as a verified match.
enum MaterialRanking {
    private static func terms(_ text: String) -> Set<String> {
        var set = Set<String>(), word = "", prior: Character?
        func flush() {
            if word.count >= 3 || word.contains(where: \.isNumber) { set.insert(word) }
            word = ""
        }
        for c in text.lowercased() {
            if let code = c.unicodeScalars.first?.value, (0x3400...0x9fff).contains(code) {
                flush()
                if let prior { set.insert(String(prior) + String(c)) }
                prior = c
            } else {
                prior = nil
                if c.isLetter || c.isNumber {
                    if word.utf8.count < 96 { word.append(c) }
                } else { flush() }
            }
        }
        flush()
        return set
    }

    static func hits(_ query: String, in items: [String]) throws -> [Int] {
        let queryTerms = terms(query)
        guard !queryTerms.isEmpty else { return [] }
        var found = [Int:Set<String>](), counts = [String:Int]()
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let overlap = queryTerms.intersection(terms(item))
            guard !overlap.isEmpty else { continue }
            found[index] = overlap
            for key in overlap { counts[key,default:0] += 1 }
        }
        var scores = [Int:Double]()
        for (index, overlap) in found {
            for term in overlap {
                let frequency = counts[term] ?? 1
                if frequency == items.count && items.count > 2 { continue }
                let specific = term.contains { $0.isASCII && $0.isNumber } && term.contains(where: \.isLetter)
                scores[index,default:0] += (specific ? 6 : 1) / Double(frequency)
            }
        }
        guard let best = scores.values.max() else { return [] }
        return scores.keys.filter { scores[$0]! >= best * 0.42 }.sorted {
            scores[$0] == scores[$1] ? $0 > $1 : scores[$0]! > scores[$1]!
        }
    }
}

extension SelectedMaterial {
    static func lines(_ data: Data, _ options: MaterialOptions) throws -> MaterialDraft {
        try options.validate(for: .text)
        let start = Date()
        guard var value = String(data: data, encoding: .utf8), !value.contains("\0") else { throw unsupported }
        if value.first == "\u{feff}" { value.removeFirst() }
        let rows = value.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard rows.count <= 100_000, rows.contains(where: { !$0.isEmpty }) else { throw narrow }
        let explicit = try options.positions(maximum: rows.count, limit: 200)
        var draft = MaterialDraft()
        if !explicit.isEmpty {
            var size = 0
            for position in explicit {
                let line = rows[position - 1]
                size += line.utf8.count
                guard size <= ChatFileAttachment.maximumFileBytes else { throw narrow }
                draft.text.append("L\(position) · \(line)")
            }
        } else {
            var fragments = [String](), locations = [String]()
            for (i, row) in rows.enumerated() {
                try Task.checkCancellation()
                var tail = row, offset = 1
                while !tail.isEmpty {
                    let piece = tail.prefix(680)
                    fragments.append(String(piece))
                    locations.append("L\(i + 1)" + (piece.endIndex == row.endIndex && offset == 1 ? "" : " chars \(offset)–\(offset + piece.count - 1)"))
                    if piece.endIndex == row.endIndex { break }
                    tail = tail.dropFirst(600)
                    offset += 600
                }
            }
            let hits = try MaterialRanking.hits(options.query, in: fragments)
            guard let first = hits.first else {
                throw MaterialSelectionError("No matching text. Select a line range or enter a more specific search.")
            }
            var keep = Set<Int>(), available = 3200
            let anchors = Array(hits.prefix(4))
            for index in anchors + [0, first-1, first+1] + anchors.flatMap({ [$0-1,$0+1] }) {
                guard fragments.indices.contains(index), !keep.contains(index) else { continue }
                let size = fragments[index].utf8.count + 36
                guard size <= available else { continue }
                keep.insert(index)
                available -= size
            }
            guard keep.contains(first) else { throw narrow }
            draft.text = keep.sorted().map { locations[$0] + " · " + fragments[$0] }
        }
        draft.coverage = ["UTF-8 excerpts from \(rows.count) lines. Gaps and overlaps possible. Check original line numbers."]
        draft.timing["search"] = ms(start)
        return draft
    }
}
