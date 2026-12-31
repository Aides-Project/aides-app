import AidesCore
import Foundation

/// A view into the attempt's immutable, already authorized snapshots. It
/// cannot open a path or issue a write. Never include these in a checkpoint.
struct ProjectToolWindow: Sendable {
    let width: Int
    let offsets: [String: Int]

    struct Excerpt {
        let range: Range<Int>
        let text: String
    }

    /// Bound to a single offer. Compare actual UTF-8 windows, since distinct
    /// offsets (or a literal search) can resolve to the very same fragment.
    /// New bytes or a steering update permit a return to an earlier window.
    struct Progress {
        private var sequence: Int?
        private var covered = [String: IndexSet]()
        private var views = Set<[String: Range<Int>]>()

        mutating func observe(_ window: ProjectToolWindow, offer: ProjectToolOffer, sequence: Int) throws {
            var ranges = [String: Range<Int>]()
            for file in offer.files {
                guard let range = try window.excerpt(file)?.range else { continue }
                ranges[file.reference] = range
                if covered[file.reference]?.contains(integersIn: range) != true {
                    covered[file.reference, default: IndexSet()].insert(integersIn: range)
                    views.removeAll(keepingCapacity: true)
                }
            }
            if self.sequence != sequence {
                self.sequence = sequence
                views.removeAll(keepingCapacity: true)
            }
            guard views.insert(ranges).inserted else { throw ProjectToolProposal.Invalid() }
        }
    }

    func excerpt(_ file: ProjectToolOffer.File) throws -> Excerpt? {
        guard let original = file.original, original.utf8.count > width else { return nil }
        let bytes = Data(original.utf8)
        let center = offsets[file.reference] ?? 0
        guard (128...4096).contains(width), bytes.indices.contains(center) else {
            throw ProjectToolProposal.Invalid()
        }
        var start = min(max(0, center - width / 2), bytes.count - width)
        var end = start + width
        while bytes[start] & 0xc0 == 0x80 { start += 1 }
        while end < bytes.count && bytes[end] & 0xc0 == 0x80 { end -= 1 }
        let range = start..<end
        return Excerpt(range: range, text: String(decoding: bytes[range], as: UTF8.self))
    }

    /// An answer is either one read batch or one complete edit proposal.
    /// Never combine the two or offer unrelated files on a follow-up.
    func request(_ output: String, offer: ProjectToolOffer) throws -> [String: Int]? {
        guard output.utf8.count <= 1 << 20,
              let value = try? ComponentJSONDocument.decode(Data(output.utf8), path: "project tool", maxDepth: 3),
              value["read"] != nil else { return nil }
        guard value.objectValue?.count == 2, value["offer"]?.stringValue == offer.nonce,
              let rows = value["read"]?.arrayValue, LookupLimits.batchSize.contains(rows.count) else {
            throw ProjectToolProposal.Invalid()
        }
        var result = [String: Int]()
        for row in rows {
            guard row.objectValue?.count == 2, let ref = row["ref"]?.stringValue, result[ref] == nil,
                  let file = offer.files.first(where: { $0.reference == ref }),
                  let original = file.original, original.utf8.count > width else {
                throw ProjectToolProposal.Invalid()
            }
            let bytes = Data(original.utf8)
            if let raw = row["offset"]?.stringValue, let offset = Int(raw),
               String(offset) == raw, bytes.indices.contains(offset) {
                result[ref] = offset
            } else if let find = row["find"]?.stringValue, (1...min(256, width / 2)).contains(find.utf8.count),
                      let match = bytes.range(of: Data(find.utf8)) {
                result[ref] = match.lowerBound + match.count / 2
            } else {
                throw ProjectToolProposal.Invalid()
            }
        }
        return result
    }
}
