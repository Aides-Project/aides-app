/// Zero-based paging for providers with a fixed page size. When available,
/// the provider's total must describe the same filtered result on every page.
/// Without a total, only a short page proves that the scan is complete.
struct ServiceOffsetWindow: Sendable {
    let limit: Int
    private let maxPages: Int
    private var accepted = 0
    private var expected: Int?
    private var complete = false
    private(set) var offset = 0

    init(limit: Int, maxPages: Int = 20) throws {
        guard (1...250_000).contains(limit), (1...100).contains(maxPages) else {
            throw ComponentAdapterError.limit
        }
        self.limit = limit
        self.maxPages = maxPages
    }

    /// Only resume a validated, non-terminal checkpoint on a page boundary.
    init(limit: Int, maxPages: Int, resuming offset: Int, total: Int) throws {
        try self.init(limit: limit, maxPages: maxPages)
        guard offset > 0, offset < total, offset.isMultiple(of: limit), offset / limit < maxPages else {
            throw ComponentAdapterError.conflict
        }
        self.offset = offset
        expected = total
        accepted = offset / limit
    }

    mutating func advance(count: Int, total: Int? = nil, nextOffset: Int? = nil) throws -> Bool {
        try Task.checkCancellation()
        guard !complete, (0...limit).contains(count), total.map({ $0 >= 0 }) != false else {
            throw ComponentAdapterError.invalid
        }
        guard accepted == 0 || total == expected else { throw ComponentAdapterError.conflict }
        let end = offset + count
        let more: Bool
        if let total {
            guard end <= total, count == min(total - offset, limit) else { throw ComponentAdapterError.conflict }
            more = end < total
        } else {
            more = count == limit
        }
        if let nextOffset, !more || nextOffset != end { throw ComponentAdapterError.conflict }
        guard !more || accepted + 1 < maxPages else { throw ComponentAdapterError.limit }
        accepted += 1
        expected = total
        offset = end
        complete = !more
        return more
    }
}
