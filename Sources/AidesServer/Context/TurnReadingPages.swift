import AidesCore
import AidesExecution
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
    var openedStatus: [String] { observations.map(\.status) }

    var moreMatches: Bool { !incomplete.isEmpty }

    func shows(_ handle: String, operation: Lookup.Operation) -> Bool {
        switch operation {
        case .read_workspace: listing.contains(handle) || activeReads[handle] != nil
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
        return lines
    }

    private struct Original: Sendable {
        let total: Int
        let handle: String
        let name: String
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

    /// Use only the verified, currently selected item's bytes. A separate
    /// row per opening lets the planning window fold a page without dropping
    /// the entire source. Reopens change recency, never byte positions.
    func planningExcerpts(_ item: ContextItem) throws -> [String]? {
        guard item.kind == .reference, let source = item.source.workspaceSource,
              let record = pages[source] else { return nil }
        return try record.visible.map { range in
            try Task.checkCancellation()
            let header = "\(record.name) · \(record.handle) UTF-8 [\(range.lowerBound),\(range.upperBound)) of \(record.total)"
            return header + "\n" + (try Self.bytes(item.text, in: range))
        }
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
                       offset: Int, label: String) throws -> Slice {
        let size = original.utf8.count
        var record = pages[source] ?? Original(total: size, handle: handle, name: label)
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
        // Every nonzero offset was issued as the previous page's end.
        // Keep the complete opened prefix in the authenticated item. Only
        // the final request fit can decide which older ranges are too large.
        pages[source] = record
        activeReads[handle] = key
        var line = "\(handle) opened UTF-8 [\(offset),\(end)) of \(size)."
        if let previous = record.offsets.filter({ $0 < offset }).max() {
            line += " Previous offset \(previous)."
        }
        line += end == size ? " End of original." : " Next offset \(end)."
        observations.removeAll { $0.handle == handle }
        observations.append((handle, line))
        let opened = record.visible.map(\.upperBound).max() ?? 0
        let span = 0..<opened
        let partial = opened < size
        return Slice(page: page, shown: try Self.bytes(original, in: span),
                     label: Self.label(label, ranges: [span], partial: partial), partial: partial)
    }

    private static func label(_ name: String, ranges: [Range<Int>], partial: Bool) -> String {
        let location = ranges.map { "\($0.lowerBound)..<\($0.upperBound)" }.joined(separator: ",")
        return name + (partial ? " · excerpt" : " · full text") + " · UTF-8 " + location
    }

    /// Each range must be a page that was actually opened. A required
    /// original keeps its opening even when a distant page was revisited.
    private func project(_ block: ContextBlock, record: Original, depth: Int, required: Bool) throws -> ContextBlock {
        var kept = Array(record.visible.suffix(depth))
        if required, !kept.contains(where: { $0.lowerBound == 0 }),
           let first = record.visible.first(where: { $0.lowerBound == 0 }) {
            kept.append(first)
        }
        if kept.count == record.visible.count { return block }
        var ranges = [Range<Int>]()
        for span in kept.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = ranges.last, last.upperBound == span.lowerBound {
                ranges[ranges.count - 1] = last.lowerBound..<span.upperBound
            } else { ranges.append(span) }
        }
        return ContextBlock(.reference, citation: block.citation,
                            label: Self.label(record.name, ranges: ranges, partial: true),
                            text: try Self.render(block.text, ranges))
    }

    /// Try the ordinary whole-original fit first. If a merged reference
    /// itself would disappear, shrink at issued page boundaries and fit
    /// again. Never change the original, its read set or the granted scope.
    func fitReply(_ blocks: [ContextBlock], scores: [String: Int], trace: inout ContextTrace,
                  budget: ContextBudget, fit: ([ContextBlock]) throws -> ModelContext) throws -> ModelContext {
        guard !pages.isEmpty else { return try fit(blocks) }
        var originals = [String: Original]()
        for citation in trace.sources where citation.kind == .reference {
            guard let source = citation.location.workspaceSource, let record = pages[source],
                  record.visible.count > 1 else { continue }
            originals[citation.id] = record
        }
        guard let maximum = originals.values.map({ $0.visible.count }).max() else { return try fit(blocks) }

        // One reference per source, in the same order, with the exact
        // ranges sent to the model also recorded for citation reopening.
        var low = 1, high = maximum
        var accepted: ModelContext?
        while low <= high {
            try Task.checkCancellation()
            let depth = high == maximum ? maximum : low + (high - low) / 2
            let candidate = try blocks.map { block -> ContextBlock in
                guard let record = originals[block.citation] else { return block }
                return try project(block, record: record, depth: depth, required: scores[block.citation] == nil)
            }
            do {
                let projected = try fit(candidate)
                let visible = Set(projected.blocks.map(\.citation))
                if originals.keys.allSatisfy(visible.contains), budget.accommodates(projected) {
                    accepted = projected
                    low = depth + 1
                    continue
                }
                if depth == 1 { accepted = projected }
            } catch ModelExecutionError.inputLimit where depth > 1 {}
            high = depth - 1
        }
        guard let result = accepted else { throw ModelExecutionError.inputLimit }
        var partial = false
        for i in trace.sources.indices {
            let source = trace.sources[i]
            guard originals[source.id] != nil,
                  let shown = result.blocks.first(where: { $0.citation == source.id }),
                  shown.label != source.label else { continue }
            partial = true
            trace.sources[i] = .init(id: source.id, kind: source.kind, location: source.location, label: shown.label)
        }
        if partial {
            let notice = "Earlier workspace pages did not fit. Cite only the supplied byte ranges."
            trace.omissions.append(notice)
            if let marked = try? result.appendingInstructions(notice), budget.accommodates(marked) { return marked }
        }
        return result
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
