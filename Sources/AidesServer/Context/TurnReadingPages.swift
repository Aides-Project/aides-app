import AidesCore
import Foundation

/// A single TurnSession owns the capabilities below. A response can request
/// an advertised offset. It cannot construct a gateway cursor or a locator.
struct TurnReadingPages: Sendable {
    static let pageSize = 6
    static let workspaceGuide = """
    search_workspace(query) finds workspace sources. For both sides of earlier chats only, add "pairs":true (query "*" for a survey). Use the same query and options with the listed offset for another page. Prefer the current area. A directory is not evidence. Open hits with read_workspace(handle), then use its exact offset to continue or go back. Offsets in originals are UTF-8 bytes. Never forward results or propose changes from them.
    """
    var historyPages = TurnHistoryPages()

    private struct Search: Hashable, Sendable {
        let query: Data
        let pairs: Bool
        let sequence: Int
    }
    private var cursors = [Search: [Int: String]]()
    private var listing = Set<String>()
    private var currentSearch: String?
    private var activeReads = [String: String]()
    private var chatNumbers = [UUID: Int]()
    private var pairNumbers = [String: Int]()
    private var observations = [(handle: String, status: String)]()
    private var directoryStatus: String?
    private var incomplete = Set<Search>()
    private var exhausted = Set<Search>()
    private var pages = [WorkspaceSource: Original]()

    func toolSpans(_ source: WorkspaceSource) -> [Range<Int>] { pages[source]?.visible ?? [] }
    private var recent = [(source: WorkspaceSource, range: Range<Int>, page: String)]()
    private(set) var hasFolded = false

    var moreMatches: Bool { !incomplete.isEmpty }

    func shows(_ handle: String, operation: Lookup.Operation) -> Bool {
        switch operation {
        case .read_workspace: listing.contains(handle) || observations.contains { $0.handle == handle }
        case .read_history: historyPages.shows(handle)
        default: true
        }
    }

    func shouldRevisit(_ op: Lookup, key: String) -> Bool {
        switch op.op {
        case .search_workspace: currentSearch != key
        case .read_workspace: op.handle.map { activeReads[$0] != key } ?? false
        case .search_history, .read_history: historyPages.shouldRevisit(op, key: key)
        default: false
        }
    }

    func cursor(for op: Lookup, sequence: Int) throws -> String? {
        let offset = op.offset ?? 0
        guard offset != 0 else { return nil }
        let id = Search(query: Data((op.query ?? "").utf8), pairs: op.pairs == true, sequence: sequence)
        guard let value = cursors[id]?[offset] else { throw LookupFailure.invalidResponse }
        return value
    }

    mutating func list(_ op: Lookup, key: String, sequence: Int, page: WorkspaceSearchPage,
                       handles: Set<String>) {
        let id = Search(query: Data((op.query ?? "").utf8), pairs: op.pairs == true, sequence: sequence)
        let start = op.offset ?? 0
        let end = start + page.hits.count
        // Visiting an earlier page does not undo a complete survey. The
        // gateway checks each cursor against the full live result set.
        listing = handles
        currentSearch = key
        var lines = ["Workspace results [\(start),\(end)) of \(page.total) visible hits."]
        if start > 0 { lines.append("Previous offset \(start - Self.pageSize).") }
        if let next = page.nextCursor {
            cursors[id, default: [:]][end] = next
            if !exhausted.contains(id) { incomplete.insert(id) }
            lines.append("More matches. Next offset \(end).")
        } else {
            incomplete.remove(id)
            exhausted.insert(id)
            lines.append("End of these results.")
        }
        directoryStatus = lines.joined(separator: " ")
    }

    mutating func restoreDirectory(_ handles: Set<String>) {
        listing = handles
        currentSearch = nil
        directoryStatus = "Restored locators only. Repeat the search to obtain current pages."
    }

    /// These numbers link the two roles without sending any chat ID, title,
    /// unreviewed snippet or hidden turn count. They are not turn ordinals.
    mutating func identity(_ source: WorkspaceSource, selected: [WorkspaceSource]? = nil) -> String {
        guard let chat = source.chat, source.kind == .message else { return "" }
        let c = chatNumbers[chat] ?? chatNumbers.count + 1
        let p = pairNumbers[source.fingerprint] ?? pairNumbers.count + 1
        chatNumbers[chat] = c
        pairNumbers[source.fingerprint] = p
        let author = source.messageAuthor == .user ? "User message" : "Assistant reply"
        var parts = [author]
        if let selected {
            let messages = selected.filter { $0.kind == .message }
            var groups = [UUID]()
            for id in messages.compactMap(\.chat) where !groups.contains(id) { groups.append(id) }
            if groups.count > 1, let index = groups.firstIndex(of: chat) {
                parts.append("chat group \(index + 1)")
            }
            let ordered = messages.filter { $0.chat == chat }
            if ordered.count > 1, let index = ordered.firstIndex(of: source) {
                parts.append("original order \(index + 1)/\(ordered.count)")
            }
        }
        parts.append("chat C\(c) · pair P\(p)")
        return parts.joined(separator: " · ")
    }

    func status(handles: [String: WorkspaceSource]) -> [String] {
        var lines = [directoryStatus].compactMap { $0 }
        for handle in listing.sorted() {
            guard let source = handles[handle], source.kind == .message,
                  let chat = source.chat.flatMap({ chatNumbers[$0] }), let pair = pairNumbers[source.fingerprint]
            else { continue }
            lines.append("\(handle) C\(chat) P\(pair) \(source.position)")
        }
        lines += observations.map(\.status)
        return lines
    }

    private struct Original: Sendable {
        let total: Int
        var offsets: Set<Int> = [0]
        var visible: [Range<Int>] = []
    }

    func coversOriginal(_ location: SourceLocation?) -> Bool {
        guard let source = location?.workspaceSource, let record = pages[source] else { return false }
        // Each read begins at a boundary issued by the previous one.
        // Disjoint pages must never be counted as an entire original.
        var next = 0
        for range in record.visible.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard range.lowerBound == next else { return false }
            next = range.upperBound
        }
        return next == record.total
    }

    /// The latest page can be far beyond the head of the merged reference.
    /// Show the opened bytes on the next decision, never a directory hit or
    /// another projection of a mandatory reference.
    func planningExcerpt(_ item: ContextItem) -> String? {
        guard item.kind == .reference,
              let source = item.source.workspaceSource,
              let latest = recent.first(where: { $0.source == source }) else { return nil }
        return "Latest open [\(latest.range.lowerBound),\(latest.range.upperBound)):\n" + latest.page
    }

    struct Slice: Sendable {
        let page: String
        let shown: String
        let label: String
        let partial: Bool
    }

    static func bytes(_ original: String, in range: Range<Int>) throws -> String {
        guard range.lowerBound >= 0, range.upperBound <= original.utf8.count,
              let part = String(bytes: original.utf8.dropFirst(range.lowerBound).prefix(range.count), encoding: .utf8)
        else { throw LookupFailure.invalidResponse }
        return part
    }

    func permits(_ offset: Int, source: WorkspaceSource) -> Bool {
        offset == 0 || pages[source]?.offsets.contains(offset) == true
    }

    mutating func open(_ original: String, source: WorkspaceSource, handle: String, key: String,
                       offset: Int, window: Int, label: String,
                       keepOpening: Bool = false) throws -> Slice {
        let size = original.utf8.count
        var record = pages[source] ?? Original(total: size)
        guard size == record.total, offset >= 0, offset < size || (offset == 0 && size == 0),
              record.offsets.contains(offset) else { throw LookupFailure.invalidResponse }
        var end = min(offset + ReviewedInterval.messageBytes, size)
        // Align to Unicode scalar boundaries. No replacement characters, no
        // skipped bytes, even for a grapheme longer than an entire page.
        if end < size {
            let bytes = original.utf8
            while end > offset && bytes[bytes.index(bytes.startIndex, offsetBy: end)] & 0xC0 == 0x80 {
                end -= 1
            }
        }
        let range = offset..<end
        let page = try Self.bytes(original, in: range)
        record.offsets.insert(offset)
        if end < size { record.offsets.insert(end) }
        record.visible.removeAll { $0 == range }
        record.visible.append(range)
        // Preserve recent pages together, keeping space for other sources.
        // ContextBudget still fits this candidate with the actual request.
        let cap = max(ReviewedInterval.messageBytes * (keepOpening ? 2 : 1), window / 2)
        var used = record.visible.reduce(0) { $0 + $1.count }
        while used > cap, record.visible.count > 1 {
            let first = keepOpening && record.visible[0].lowerBound == 0 ? 1 : 0
            used -= record.visible.remove(at: first).count
            hasFolded = true
        }
        pages[source] = record
        recent.removeAll { $0.source == source }
        recent.append((source, range, page))
        recent = Array(recent.suffix(LookupLimits.batchSize.upperBound))
        activeReads[handle] = key
        var line = "\(handle) opened UTF-8 [\(offset),\(end)) of \(size)."
        if let previous = record.offsets.filter({ $0 < offset }).max() {
            line += " Previous offset \(previous)."
        }
        line += end == size ? " End of original." : " Next offset \(end)."
        observations.removeAll { $0.handle == handle }
        observations.append((handle, line))
        observations = Array(observations.suffix(Self.pageSize))
        var ranges = [Range<Int>]()
        for span in record.visible.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = ranges.last, last.upperBound == span.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<span.upperBound
            } else { ranges.append(span) }
        }
        let partial = ranges != [0..<size]
        let body = try Self.render(original, ranges)
        let location = ranges.map { "\($0.lowerBound)..<\($0.upperBound)" }.joined(separator: ",")
        return Slice(page: page, shown: body,
                     label: label + (partial ? " · excerpt" : " · full text") + " · UTF-8 " + location,
                     partial: partial)
    }

    static func render(_ original: String, _ ranges: [Range<Int>]) throws -> String {
        try ranges.map { try bytes(original, in: $0) }.joined(separator: "\n[…]\n")
    }
}

extension ServerState {
    /// Resolve only host-issued byte spans. The original signature, current
    /// device and source checks are performed by the citation gateway.
    func receivedOrdinaryPage(task: UUID, key: String, original: String) throws -> String {
        let citations = context.traces[task]?.sources.filter { $0.id == key } ?? []
        guard citations.count == 1, let citation = citations.first,
              let source = citation.location.workspaceSource, citation.kind == .reference,
              citation.location == source.location else { throw OperationGateway.Denied() }
        // Workspace names can themselves contain the string "UTF-8".
        // A host suffix is mandatory only on a paged, discovered original.
        let request = context.requests[task]
        let needsRange = request?.permitsContinuedPlanning == true &&
            [.message, .memory, .document].contains(source.kind) &&
            request?.selection?.workspaceSources?.contains(source) != true
        guard let marker = citation.label.range(of: " · UTF-8 ", options: .backwards),
              citation.label[..<marker.lowerBound].hasSuffix(" · full text") ||
              citation.label[..<marker.lowerBound].hasSuffix(" · excerpt") else {
            guard !needsRange else { throw OperationGateway.Denied() }
            return original
        }
        let suffix = String(citation.label[marker.upperBound...])
        let full = citation.label[..<marker.lowerBound].hasSuffix(" · full text")
        if full {
            guard suffix == "0..<\(original.utf8.count)" else { throw OperationGateway.Denied() }
            return original
        }
        var ranges = [Range<Int>]()
        for span in suffix.components(separatedBy: ",") {
            let pair = span.components(separatedBy: "..<")
            guard pair.count == 2, let start = Int(pair[0]), let end = Int(pair[1]),
                  start >= (ranges.last?.upperBound ?? 0), start < end, end <= original.utf8.count,
                  span == "\(start)..<\(end)" else { throw OperationGateway.Denied() }
            ranges.append(start..<end)
        }
        guard ranges.reduce(0, { $0 + $1.count }) < original.utf8.count else { throw OperationGateway.Denied() }
        return try TurnReadingPages.render(original, ranges)
    }
}
