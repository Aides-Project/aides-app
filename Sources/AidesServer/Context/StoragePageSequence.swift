import AidesCore
import Foundation

/// Proof for one unfiltered, default-order storage list. This only decides
/// whether to stop. It cannot admit a read, change a limit or invent a page.
struct StoragePageSequence {
    let target: SourceLocation
    let revision: Int
    let operation: String
    private(set) var total: Int?
    private(set) var ids = Set<String>()
    private(set) var stride: Int?
    private(set) var lastOffset: Int?

    var complete: Bool { total == ids.count }

    init(target: SourceLocation, revision: Int, operation: String) {
        self.target = target
        self.revision = revision
        self.operation = operation
    }

    /// Reconstruct the exact input fingerprint at the next contiguous offset.
    /// The signed location, full retained result and storage revision must
    /// agree. A JSON partial flag describes this page, not the next page.
    mutating func accept(_ read: VerifiedEvidence.Read, text: String, limitHint: Int?) throws -> Bool {
        let offset = ids.count
        guard !complete, !read.automatic, read.operation == .read_operation, read.target == target,
              read.points.count == 1, let point = read.points.first,
              point.location == SourceLocation(target.id, version: target.version,
                  position: "operation/\(operation)/\(revision)/\(point.digest)"),
              point == VerifiedEvidence.Point(point.location, text),
              let data = try? JSONDecoder().decode(CJ.self, from: Data(text.utf8)),
              data["revision"]?.intValue == revision, let size = data["total"]?.intValue,
              size >= offset, total == nil || total == size, let rows = data["items"]?.arrayValue,
              data["partial"] == .bool(offset > 0 || rows.count < size),
              size == 0 ? read.outcome == .noMatch : read.outcome == .hit,
              rows.count > 0 || (offset == 0 && size == 0) else { return false }

        let keys = rows.compactMap { $0["id"]?.stringValue }
        let added = Set(keys)
        guard added.count == rows.count, !added.contains(""), ids.isDisjoint(with: added) else { return false }

        // The hint is untrusted. The receipt confirms the actual query, so
        // a changed sort, predicate or a short/overlapping page cannot pass.
        let sizes = [limitHint, stride, rows.count].compactMap { $0 }
        guard let limit = try sizes.first(where: { value in
            guard (1...500).contains(value), rows.count == min(value, size - offset) else { return false }
            return try read.isPage(offset: offset, limit: value)
        }) else { return false }
        if stride == nil { stride = limit }
        lastOffset = offset
        total = size
        ids.formUnion(added)
        return true
    }
}
