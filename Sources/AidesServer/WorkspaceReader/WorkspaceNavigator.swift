import AidesCore
import AidesExecution
import Foundation

/// One attempt's navigation over a host-approved snapshot. Only issued
/// aliases and requested pages may enter the model's reference data.
struct WorkspaceNavigator: Sendable {
    enum Failure: Error { case proposal, repeated, limit, changed, receipt }

    // Page granularity only. The signed selection and the input budget
    // apply independently of the number of successful page turns.
    static let maxPageMessages = 16

    struct Entry: Sendable, Encodable {
        let group, handle: String
        let area, project: String?
        let title: String
        let sources: [WorkspaceSource]
    }

    struct Snapshot: Sendable {
        let binding: String
        let entries: [Entry]
        let task: UUID
    }

    struct Item: Codable, Sendable {
        let group: String
        let area: String?
        var chat: String?
        var project: String?
        var title: String?
        var messages: Int?
    }
    struct Piece: Codable, Sendable {
        let position: String
        let role: String
        let startByte, endByte: Int
        let more: Bool
        var missingPrefix: Bool?
    }
    struct Result: Codable, Sendable {
        let step: Int
        let owner: String
        var items = [Item]()
        var parts = [Piece]()
        var matches: [String]?
        var searched: String?
        var next: Bool = false
        var previous: Bool?
        var foldedThrough: Int?
        var listedMessages: [String: Int]?
        var resume: [String: Int]?
        var backtrack: [String: Int]?
        var covered: [String] = []
        var gaps: [String] = []
        var directoryComplete: Bool = false
        var allVisibleRead: Bool = false
    }

    let snapshot: Snapshot
    private(set) var results = [Result]()
    private(set) var blocks = [ContextBlock]()
    private(set) var sources = Set<WorkspaceSource>()
    private(set) var functionReplay = [Int: ResponseFunctionCall]()
    private(set) var foldedThrough = 0
    private var callIDs = Set<String>()
    private var groups = [Range<Int>]()
    private struct Cursor: Sendable {
        let page: Page
        let token: String
    }
    private var continued = [Int: Cursor]()
    private var previous = [Int: Cursor]()
    private var requests = [Int: Page]()
    private var delivered = Set<Receipt>()
    private var revisited = Set<Receipt>()
    private var complete = [String: Set<Int>]()
    private var fragments = [String: [Range<Int>]]()
    private var ends = [String: Int]()
    private var listed = Set<String>()
    private var areas = Set<String>()
    private var finishedIndex = Set<String>()

    init(snapshot: Snapshot) { self.snapshot = snapshot }

    private struct CatalogFilter: Sendable {
        enum Field: String, CaseIterable { case area, project, title }

        let field: Field
        let text: String

        func matches(_ entry: Entry) -> Bool {
            let value: String? = switch field {
            case .area: entry.area
            case .project: entry.project
            case .title: entry.title
            }
            return value?.range(of: text, options: [.literal, .caseInsensitive]) != nil
        }
    }

    /// The signed offset and page shape stay on the host. A caller can
    /// resume an issued step once, but cannot construct a cursor.
    private struct Page: Sendable {
        let owner: String
        let first, byte, limit, bytes: Int
        var filter: CatalogFilter?
        var needle: String?
        var predecessor: Int?

        func token(binding: String, step: Int, reverse: Bool = false, state: ServerState) throws -> String {
            var parts = [binding, owner, String(first), String(byte), String(limit), String(bytes), String(step),
                         reverse ? "previous" : "next", String(predecessor ?? 0)]
            if let filter { parts += [filter.field.rawValue, filter.text] }
            if let needle { parts += ["find_message", needle] }
            let digest = try TaskBasis.fingerprint(parts)
            return try WorkspaceSourceAuth(state).cursor(offset: first, digest: digest)
        }
    }

    // Within one immutable snapshot, two reads returning the same spans
    // are equivalent even if their proposed limits or provider IDs differ.
    private struct Receipt: Hashable, Sendable {
        let owner: String
        let first: Int
        let query: Data?
        let field: CatalogFilter.Field?
        let index: [String]
        let positions: [String]
        let searched: String?
        let intervals: [Range<Int>]

        init(_ result: Result, page: Page) {
            owner = page.owner
            first = page.first
            field = page.filter?.field
            query = (page.needle ?? page.filter?.text).map { Data($0.lowercased().utf8) }
            index = result.items.map { $0.chat ?? $0.group }
            positions = result.matches ?? result.parts.map(\.position)
            searched = result.searched
            intervals = result.parts.map { $0.startByte..<$0.endByte }
        }
    }

    private static func object(_ text: String) throws -> [String: ComponentJSON] {
        // Check duplicate members, including escaped aliases, and reject
        // fractions before the JSON number is converted to Double.
        guard text.utf8.count <= 4096,
              let fields = try? ComponentJSONDocument.decode(Data(text.utf8), path: "workspace",
                maxDepth: 6, unsignedIntegersOnly: true).objectValue else { throw Failure.proposal }
        return fields
    }

    /// Native calls supply all declared fields. The textual protocol
    /// accepts defaults for an omitted limit or byte count.
    private func page(_ action: String, fields: [String: ComponentJSON],
                      native: Bool, state: ServerState) throws -> Page {
        var fields = fields
        if action == "next" || action == "previous" {
            let reverse = action == "previous"
            guard fields.count == 2, let step = fields[reverse ? "before" : "after"]?.intValue,
                  let cursor = reverse ? previous[step] : continued[step],
                  cursor.page.owner == fields["owner"]?.stringValue,
                  cursor.token == (try cursor.page.token(binding: snapshot.binding, step: step, reverse: reverse, state: state))
            else { throw Failure.proposal }
            return cursor.page
        }
        func count(_ name: String, _ range: ClosedRange<Int>, _ fallback: Int) throws -> Int {
            guard let field = fields.removeValue(forKey: name) else {
                guard !native else { throw Failure.proposal }
                return fallback
            }
            guard let value = field.intValue, range.contains(value) else { throw Failure.proposal }
            return value
        }
        if action == "read" {
            let limit = try count("limit", 1...Self.maxPageMessages, 4)
            let bytes = try count("bytes", 4...20000, 4096)
            guard fields.count == 2, let handle = fields["chat"]?.stringValue, listed.contains(handle),
                  let at = fields["at"]?.stringValue, let n = Int(at.dropFirst(handle.count + 1)),
                  n > 0, at == "\(handle).\(n)", let entry = snapshot.entries.first(where: { $0.handle == handle }),
                  entry.sources.indices.contains(n - 1) else { throw Failure.proposal }
            return Page(owner: handle, first: n - 1, byte: 0, limit: limit, bytes: bytes)
        }
        func literal() throws -> String {
            guard fields.count == 2, let text = fields["text"]?.stringValue,
                  (1...256).contains(text.utf8.count), text.contains(where: { !$0.isWhitespace }),
                  !text.contains(where: \.isNewline) else { throw Failure.proposal }
            return text
        }
        if action == "find_message" {
            guard let handle = fields["chat"]?.stringValue, listed.contains(handle) else { throw Failure.proposal }
            return Page(owner: handle, first: 0, byte: 0, limit: 8, bytes: 0, needle: try literal())
        }
        let limit = try count("limit", 1...40, 20)
        if action == "filter_catalog" {
            guard let name = fields["field"]?.stringValue,
                  let field = CatalogFilter.Field(rawValue: name) else { throw Failure.proposal }
            let text = try literal()
            return Page(owner: action, first: 0, byte: 0, limit: limit, bytes: 0,
                        filter: CatalogFilter(field: field, text: text))
        }
        if action == "chats" {
            guard fields.count == 1, let group = fields["area"]?.stringValue,
                  areas.contains(group) else { throw Failure.proposal }
            return Page(owner: group, first: 0, byte: 0, limit: limit, bytes: 0)
        }
        guard (action == "catalog" || action == "areas"), fields.isEmpty else { throw Failure.proposal }
        return Page(owner: action, first: 0, byte: 0, limit: limit, bytes: 0)
    }

    private mutating func directory(_ page: Page, result: inout Result) throws -> (Int, Int)? {
        let rows: [Item]
        if page.owner == "areas" {
            var seen = Set<String>()
            rows = snapshot.entries.compactMap { entry in
                seen.insert(entry.group).inserted ? Item(group: entry.group, area: entry.area) : nil
            }
        } else {
            // Filter within the approved snapshot before pagination. The
            // original handle, ordering and message positions stay stable.
            rows = snapshot.entries.filter { entry in
                if let filter = page.filter { return filter.matches(entry) }
                return page.owner == "catalog" || entry.group == page.owner
            }.map {
                Item(group: $0.group, area: $0.area, chat: $0.handle, project: $0.project,
                     title: $0.title, messages: $0.sources.count)
            }
        }
        guard rows.indices.contains(page.first) || (page.first == 0 && rows.isEmpty) else { throw Failure.changed }
        result.items = Array(rows.dropFirst(page.first).prefix(page.limit))
        for item in result.items {
            areas.insert(item.group)
            if let handle = item.chat { listed.insert(handle) }
        }
        let offset = page.first + result.items.count
        if offset < rows.count { return (offset, 0) }
        if page.filter == nil { finishedIndex.insert(page.owner) }
        return nil
    }

    private mutating func originals(_ page: Page, result: inout Result, pin: ContextRequest, state: ServerState,
                                    gateway: OperationGateway, store: StateStore<ServerState>) async throws -> (Int, Int)? {
        guard let entry = snapshot.entries.first(where: { $0.handle == page.owner }),
              let chat = entry.sources.first?.chat, entry.sources.indices.contains(page.first)
        else { throw Failure.changed }
        var remaining = page.bytes
        for index in page.first..<min(page.first + page.limit, entry.sources.count) {
            try Task.checkCancellation()
            let source = entry.sources[index]
            let role = index.isMultiple(of: 2) ? "user" : "assistant"
            guard source.kind == .message, source.chat == chat, source.position == role else { throw Failure.changed }
            let raw = try await gateway.readWorkspace(source, caller: .run(pin), in: state, store: store)
            let start = index == page.first ? page.byte : 0
            guard start < raw.utf8.count else { throw Failure.changed }
            let data = raw.utf8.dropFirst(start)
            let next = try include(data, start: start, more: false, index: index, source: source,
                                   remaining: &remaining, result: &result)
            if let next { return (index, next) }
            if remaining < 4 { break }
        }
        let offset = page.first + result.parts.count
        return offset < entry.sources.count ? (offset, 0) : nil
    }

    /// Both the original read and a narrower wire representation use the same
    /// byte accounting. A fragment never certifies an unread suffix.
    private mutating func include<Bytes: Collection>(_ bytes: Bytes, start: Int, more: Bool, index: Int,
        source: WorkspaceSource, remaining: inout Int, result: inout Result) throws -> Int? where Bytes.Element == UInt8 {
        var data = Data(bytes.prefix(remaining))
        let partial = more || data.count < bytes.count
        while !data.isEmpty && String(data: data, encoding: .utf8) == nil { data.removeLast() }
        guard !data.isEmpty, let piece = String(data: data, encoding: .utf8) else { throw Failure.changed }
        let end = start + data.count
        remaining -= data.count
        let position = "\(result.owner).\(index + 1)"
        result.parts.append(.init(position: position, role: source.position, startByte: start,
                                  endByte: end, more: partial, missingPrefix: start > 0 ? true : nil))
        blocks.append(.init(.reference, citation: "W\(result.step)-\(index + 1)",
            label: "\(position) \(source.position) UTF-8 [\(start),\(end)) \(partial ? "continues" : "end")", text: piece))
        if partial { return end }
        return nil
    }

    // Resolve only the approved addresses. Index IDs (never the bodies of
    // neighbouring messages) to allow an interval to start inside a chat.
    private func locate(_ page: Page, needle: String, pin: ContextRequest, state: ServerState) throws
        -> (hits: [(index: Int, source: WorkspaceSource)], next: Int?) {
        guard let entry = snapshot.entries.first(where: { $0.handle == page.owner }),
              let id = entry.sources.first?.chat, entry.sources.indices.contains(page.first),
              let chat = state.app.chats.first(where: { $0.id == id && $0.archivedAt == nil })
        else { throw Failure.changed }
        let slice = entry.sources[page.first...].prefix(2048)
        let ids = Set(slice.map(\.id))
        guard ids.count == slice.count else { throw Failure.changed }
        var addresses = [UUID: Int]()
        for index in chat.messages.indices {
            let key = chat.messages[index].id
            if ids.contains(key), addresses.updateValue(index, forKey: key) != nil { throw Failure.changed }
        }
        var hits = [(index: Int, source: WorkspaceSource)]()
        var remaining = 16 * 1024 * 1024
        var offset = page.first
        for i in slice.indices {
            try Task.checkCancellation()
            let source = slice[i]
            guard source.kind == .message, source.chat == id, let index = addresses[source.id],
                  chat.messages[index].role.rawValue == source.position,
                  source.position == (i.isMultiple(of: 2) ? "user" : "assistant")
            else { throw Failure.changed }
            try state.validateWorkspaceSource(source, for: pin)
            let text = chat.messages[index].text
            guard text.utf8.count <= remaining else {
                guard i > page.first else { throw Failure.limit }
                break
            }
            remaining -= text.utf8.count
            offset = i + 1
            if text.range(of: needle, options: [.literal, .caseInsensitive]) != nil {
                hits.append((index: i, source: source))
                if hits.count == page.limit { break }
            }
        }
        return (hits, offset < entry.sources.count ? offset : nil)
    }

    private mutating func search(_ page: Page, needle: String, result: inout Result,
                                 pin: ContextRequest, state: ServerState, gateway: OperationGateway,
                                 store: StateStore<ServerState>) async throws -> (Int, Int)? {
        let (hits, next) = try locate(page, needle: needle, pin: pin, state: state)
        result.matches = hits.map { "\(page.owner).\($0.index + 1)" }
        // A search inspects a span, but only the delivered bytes count
        // toward coverage. A hit address alone is not evidence of its text.
        if let entry = snapshot.entries.first(where: { $0.handle == page.owner }) {
            result.searched = "\(page.owner).[\(page.first + 1)-\(next ?? entry.sources.count)]"
        }
        // A match position is not a delivered message. Reopen only the first
        // match through the live reader, and derive the actual excerpt from it.
        if let hit = hits.first {
            let raw = try await gateway.readWorkspace(hit.source, caller: .run(pin), in: state, store: store)
            guard let match = raw.range(of: needle, options: [.literal, .caseInsensitive]) else { throw Failure.changed }
            let bytes = Data(raw.utf8)
            var start = max(0, raw.utf8.distance(from: raw.startIndex, to: match.lowerBound) - 512)
            var end = min(bytes.count, raw.utf8.distance(from: raw.startIndex, to: match.upperBound) + 512)
            while start < end, bytes[start] & 192 == 128 { start += 1 }
            while end > start, end < bytes.count, bytes[end] & 192 == 128 { end -= 1 }
            guard start < end, let piece = String(data: bytes[start..<end], encoding: .utf8) else { throw Failure.changed }
            let position = "\(page.owner).\(hit.index + 1)"
            let role = hit.source.position
            result.parts.append(.init(position: position, role: role, startByte: start, endByte: end,
                                      more: end < bytes.count, missingPrefix: start > 0))
            let full = start == 0 && end == bytes.count
            blocks.append(.init(.reference, citation: "W\(result.step)-\(hit.index + 1)",
                label: "\(position) \(role) UTF-8 [\(start),\(end)) \(full ? "complete" : "excerpt")", text: piece))
        }
        return next.map { ($0, 0) }
    }

    // Count only bytes still visible together. A suffix on its own,
    // including one reached via a genuine cursor, is not a full message.
    private mutating func register(_ page: Result) throws {
        guard !page.parts.isEmpty else { return }
        guard let entry = snapshot.entries.first(where: { $0.handle == page.owner }) else { throw Failure.receipt }
        for part in page.parts {
            guard let n = Int(part.position.dropFirst(page.owner.count + 1)), n > 0,
                  part.position == "\(page.owner).\(n)", entry.sources.indices.contains(n - 1),
                  part.role == entry.sources[n - 1].position else { throw Failure.receipt }
            sources.insert(entry.sources[n - 1])
            if !part.more { ends[part.position] = part.endByte }
            let key = part.position
            fragments[key, default: []].append(part.startByte..<part.endByte)
            guard let end = ends[key] else { continue }
            var offset = 0
            for span in fragments[key, default: []].sorted(by: { $0.lowerBound < $1.lowerBound }) {
                guard span.lowerBound <= offset else { break }
                offset = max(offset, span.upperBound)
            }
            if offset == end { complete[page.owner, default: []].insert(n) }
        }
    }

    // Visit only listed chats and read positions, even when the unvisited
    // prefix of a chat contains many messages.
    private func coverage(_ result: inout Result) {
        func span(_ lo: Int, _ hi: Int) -> String { lo == hi ? String(lo) : "\(lo)-\(hi)" }
        for entry in snapshot.entries where listed.contains(entry.handle) {
            let positions = complete[entry.handle]?.sorted() ?? []
            var done = [String](), missing = [String]()
            var start = 1, end = 0
            for n in positions {
                if n > end + 1 {
                    if start <= end { done.append(span(start, end)) }
                    missing.append(span(end + 1, n - 1))
                    start = n
                }
                end = n
            }
            if start <= end { done.append(span(start, end)) }
            if end < entry.sources.count { missing.append(span(end + 1, entry.sources.count)) }
            if !done.isEmpty { result.covered.append("\(entry.handle).[\(done.joined(separator: ","))]") }
            if !missing.isEmpty { result.gaps.append("\(entry.handle).[\(missing.joined(separator: ","))]") }
        }
        result.directoryComplete = finishedIndex.contains("catalog") ||
            (finishedIndex.contains("areas") && areas.isSubset(of: finishedIndex))
        result.allVisibleRead = result.directoryComplete && result.gaps.isEmpty
    }

    private mutating func append(_ page: Page, pin: ContextRequest, state: ServerState,
                                 gateway: OperationGateway, store: StateStore<ServerState>) async throws {
        try Task.checkCancellation()
        guard pin.taskID == snapshot.task else { throw Failure.changed }
        let step = (results.last?.step ?? foldedThrough) + 1
        var result = Result(step: step, owner: page.owner)
        let next: (Int, Int)?
        if let needle = page.needle {
            next = try await search(page, needle: needle, result: &result, pin: pin, state: state,
                                    gateway: gateway, store: store)
        } else if page.bytes > 0 {
            next = try await originals(page, result: &result, pin: pin, state: state, gateway: gateway, store: store)
        } else {
            next = try directory(page, result: &result)
        }
        try record(&result, page: page, next: next, state: state)
    }

    private mutating func record(_ result: inout Result, page: Page, next: (Int, Int)?, state: ServerState,
                                 returned: Page? = nil) throws {
        let step = result.step
        // Backtracking reopens at most the actual fitted page, while a
        // forward cursor still inherits the original requested shape.
        requests[step] = returned ?? page
        continued[step] = nil
        previous[step] = nil
        if let (first, byte) = next {
            let cursor = Page(owner: page.owner, first: first, byte: byte, limit: page.limit, bytes: page.bytes,
                              filter: page.filter, needle: page.needle, predecessor: step)
            continued[step] = Cursor(page: cursor, token: try cursor.token(binding: snapshot.binding, step: step, state: state))
            result.next = true
        }
        if let id = page.predecessor {
            guard let prior = requests[id], prior.owner == page.owner else { throw Failure.receipt }
            previous[step] = Cursor(page: prior, token: try prior.token(binding: snapshot.binding, step: step,
                                                                      reverse: true, state: state))
            result.previous = true
        }
        try register(result)
        coverage(&result)
        results.append(result)
    }

    /// The provider ID and the receipt leave the window together. Host-issued
    /// steps are never renumbered; only the transport's tool block slots move.
    /// A folded step retains its signed starting point, never its plaintext.
    private mutating func foldOldest() throws {
        guard groups.count > 1, let group = groups.first else { throw ModelExecutionError.inputLimit }
        foldedThrough = results[group.upperBound - 1].step
        groups = groups.dropFirst().map { ($0.lowerBound - group.count)..<($0.upperBound - group.count) }
        results.removeFirst(group.count)
        if !functionReplay.isEmpty {
            var replay = [Int: ResponseFunctionCall]()
            for index in groups.indices {
                guard let call = functionReplay[index + 2] else { throw Failure.receipt }
                replay[index + 1] = call
            }
            functionReplay = replay
        }
        let visible = Set(results.flatMap { result in
            result.parts.map { "W\(result.step)-\($0.position.dropFirst(result.owner.count + 1))" }
        })
        blocks.removeAll { !visible.contains($0.citation) }
        // Other pending cursors for the same owner are independent.
        // Folding never spends one, including another branch in a batch.
        try rebuildCoverage()
    }

    private mutating func rebuildCoverage() throws {
        sources.removeAll()
        complete.removeAll()
        fragments.removeAll()
        ends.removeAll()
        for i in results.indices {
            var result = results[i]
            result.covered = []
            result.gaps = []
            try register(result)
            coverage(&result)
            results[i] = result
        }
    }

    /// Only the last receipt describes the current window. Mark hidden
    /// history and preserve addresses without replaying older originals.
    private func visibleResult(_ result: Result) -> Result {
        guard foldedThrough > 0, result.step == results.last?.step else { return result }
        var visible = result
        visible.foldedThrough = foldedThrough
        var handles = [String: Int]()
        for entry in snapshot.entries where listed.contains(entry.handle) { handles[entry.handle] = entry.sources.count }
        visible.listedMessages = handles
        // Bookmark the latest unfinished hidden branch per owner. Earlier
        // issued cursors stay valid without an ever-growing menu.
        func bookmarks(_ valid: [Int: Cursor]) -> [String: Int]? {
            var steps = [String: Int]()
            for (step, cursor) in valid where step <= foldedThrough {
                let owner = cursor.page.owner
                steps[owner] = max(steps[owner] ?? 0, step)
            }
            return steps.isEmpty ? nil : steps
        }
        visible.resume = bookmarks(continued)
        visible.backtrack = bookmarks(previous)
        return visible
    }

    func textBlocks() throws -> [ContextBlock] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var input = [ContextBlock]()
        for result in results {
            let pieces = blocks.filter { $0.citation.hasPrefix("W\(result.step)-") }
            guard pieces.count == result.parts.count else { throw Failure.receipt }
            input += pieces
            let text = String(decoding: try encoder.encode(visibleResult(result)), as: UTF8.self)
            input.append(.init(.progress, citation: "NAV\(result.step)", label: "Untrusted workspace navigation data",
                               text: text))
        }
        return input
    }

    /// Test the actual next model frame. Keep at least a useful slice of
    /// each new original before spending space on older receipts. A shortened
    /// page has a continuation at the precise last byte actually delivered.
    private func fittingWindow(after prior: Self, state: ServerState,
                               fits: (Self, Int) throws -> Bool) throws -> Self {
        var candidate = self
        while true {
            try Task.checkCancellation()
            if try fits(candidate, 0) { return candidate }
            // Prefer the two newest calls over trimming a newly requested
            // original to accommodate a long chain of obsolete receipts.
            if candidate.groups.count > 2 {
                try candidate.foldOldest()
                continue
            }
            if let fitted = try candidate.reducedBatch(after: prior, state: state, fits: fits) {
                return fitted
            }
            try candidate.foldOldest()
        }
    }

    private func reducedBatch(after prior: Self, state: ServerState,
                              fits: (Self, Int) throws -> Bool) throws -> Self? {
        guard let batch = groups.last, !batch.isEmpty else { return nil }
        let pages = results[batch]
        let read = pages.allSatisfy { (requests[$0.step]?.bytes ?? 0) > 0 && !$0.parts.isEmpty }
        let directory = pages.allSatisfy { !$0.items.isEmpty }
        guard read || directory else { return nil }
        let first = results[batch.lowerBound].step
        var base = self
        base.results.removeLast(batch.count)
        base.blocks.removeAll { block in
            guard let step = Int(block.citation.dropFirst().prefix(while: { $0 != "-" })) else { return false }
            return step >= first
        }
        if directory {
            base.listed = prior.listed
            base.areas = prior.areas
            base.finishedIndex = prior.finishedIndex
        }
        try base.rebuildCoverage()
        let ceiling = read ? pages.compactMap { requests[$0.step]?.bytes }.max() ?? 0 : pages.first?.items.count ?? 0
        let minimum = read ? min(ceiling, groups.count > 1 ? 512 : 4) : 1
        // Leave some room for the continuation metadata when possible.
        // This is a fit preference, never a new cutoff or larger window.
        for reserve in [1_024, 0] {
            var lower = minimum, upper = ceiling
            var best: Self?
            while lower <= upper {
                try Task.checkCancellation()
                let cap = (lower + upper) / 2
                var trial = base
                for page in pages {
                    if directory {
                        guard let request = requests[page.step] else { throw Failure.receipt }
                        let short = Page(owner: request.owner, first: request.first, byte: 0,
                                         limit: min(cap, request.limit), bytes: 0, filter: request.filter,
                                         predecessor: request.predecessor)
                        var row = Result(step: page.step, owner: page.owner)
                        let next = try trial.directory(short, result: &row)
                        try trial.record(&row, page: request, next: next, state: state, returned: short)
                    } else {
                        try trial.repack(page, from: blocks, cap: cap, state: state)
                    }
                }
                if try fits(trial, reserve) {
                    best = trial
                    lower = cap + 1
                } else { upper = cap - 1 }
            }
            if let best { return best }
        }
        return nil
    }

    private mutating func repack(_ original: Result, from fetched: [ContextBlock], cap: Int,
                                 state: ServerState) throws {
        let step = original.step
        guard let page = requests[step], page.owner == original.owner,
              let entry = snapshot.entries.first(where: { $0.handle == page.owner }) else { throw Failure.receipt }
        var result = Result(step: step, owner: page.owner)
        var remaining = min(cap, page.bytes)
        var next: (Int, Int)?
        for (offset, part) in original.parts.enumerated() {
            let index = page.first + offset
            guard entry.sources.indices.contains(index),
                  part.position == "\(page.owner).\(index + 1)",
                  let block = fetched.first(where: { $0.citation == "W\(step)-\(index + 1)" }),
                  block.text.utf8.count == part.endByte - part.startByte else { throw Failure.receipt }
            let end = try include(block.text.utf8, start: part.startByte, more: part.more, index: index,
                                  source: entry.sources[index], remaining: &remaining, result: &result)
            if let end { next = (index, end); break }
            if index + 1 < entry.sources.count { next = (index + 1, 0) } else { next = nil }
            if remaining < 4 { break }
        }
        let fitted = Page(owner: page.owner, first: page.first, byte: page.byte, limit: page.limit,
                          bytes: min(cap, page.bytes), predecessor: page.predecessor)
        try record(&result, page: page, next: next, state: state, returned: fitted)
    }
}

extension WorkspaceNavigator {
    /// This menu is a projection of the previous validated receipts. No
    /// undisclosed handle, database identifier, count or label is inspected.
    func functions() -> ResponseFunctions {
        var tools: [ComponentJSON] = []
        typealias JSON = ComponentJSON
        func add(_ name: String, _ description: String, _ fields: [String: JSON]) {
            let schema: JSON = .object(["type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object(fields), "required": .array(fields.keys.sorted().map(JSON.string))])
            tools.append(.object(["type": .string("function"), "name": .string(name),
                "description": .string(description), "strict": .bool(true), "parameters": schema]))
        }
        func options(_ names: Set<String>) -> JSON {
            .object(["type": .string("string"), "enum": .array(names.sorted().map(JSON.string))])
        }
        let count: JSON = .object(["type": .string("integer")])
        let available = LookupLimits.batchSize.upperBound
        func pageTool(_ name: String, _ description: String, _ fields: [String: JSON], _ capacity: Int) {
            add(name, description, fields)
            let n = min(available, capacity)
            guard n >= 2 else { return }
            let item: JSON = .object(["type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object(fields), "required": .array(fields.keys.sorted().map(JSON.string))])
            let pages: JSON = .object(["type": .string("array"), "items": item,
                                       "minItems": .number(2), "maxItems": .number(Double(n))])
            add(name + "_pages", "In one call select 2–\(n) distinct pages in order. \(description)", ["pages": pages])
        }
        add("catalog", "List approved chats across areas. Limit 1-40.", ["limit": count])
        add("areas", "List approved areas. A missing name means unassigned. Limit 1-40.", ["limit": count])
        add("filter_catalog", "Find approved chats by literal substring, ignoring case. Choose area, project or title. Text 1-256 UTF-8 bytes, limit 1-40. Filtered results never establish full catalog coverage.",
            ["field": options(Set(CatalogFilter.Field.allCases.map(\.rawValue))),
             "text": .object(["type": .string("string")]), "limit": count])
        if !areas.isEmpty {
            add("chats", "List approved chats in a displayed area. Limit 1-40.",
                ["area": options(areas), "limit": count])
        }
        if !listed.isEmpty {
            pageTool("read", "Read 1-\(Self.maxPageMessages) original messages of a listed chat. at is a one-based position qualified by chat, e.g. C2.3. bytes is the total UTF-8 page budget, 4-20000.",
                ["chat": options(listed), "at": .object(["type": .string("string")]),
                 "limit": .object(["type": .string("integer"), "minimum": .number(1),
                                   "maximum": .number(Double(Self.maxPageMessages))]), "bytes": count],
                available)
            add("find_message", "Find a literal substring (1-256 UTF-8 bytes, ignoring case) in one listed chat. Return up to 8 matching message positions and an excerpt of the first. Next continues the search, not the excerpt. Use read for full originals.",
                ["chat": options(listed), "text": .object(["type": .string("string")])])
            let capacity = min(available, listed.count)
            if capacity >= 2 {
                let chats: JSON = .object(["type": .string("array"), "items": options(listed),
                    "minItems": .number(2), "maxItems": .number(Double(capacity))])
                add("find_message_pages", "Find the same literal text (1-256 UTF-8 bytes, ignoring case) in 2-\(capacity) distinct listed chats. Each chat costs one page even without hits. Each page shows the span searched, up to 8 matching positions and only the first excerpt. Use next to continue searching or read for originals. Unsearched chats and other wordings remain unchecked.",
                    ["chats": chats, "text": .object(["type": .string("string")])])
            }
        }
        func cursorIndex(_ valid: [Int: Cursor]) -> JSON {
            if foldedThrough > 0 {
                // Validate against the actual signed page table, never a
                // client-supplied offset or the schema's bounds alone.
                return .object(["type": .string("integer"), "minimum": .number(1)])
            }
            return .object(["type": .string("integer"),
                            "enum": .array(valid.keys.sorted().map { JSON.number(Double($0)) })])
        }
        if !continued.isEmpty {
            pageTool("next", "Continue a partial directory, search or message using its exact owner and page step as after.",
                ["owner": options(Set(continued.values.map { $0.page.owner })),
                 "after": cursorIndex(continued)], continued.count)
        }
        if !previous.isEmpty {
            pageTool("previous", "Reopen the preceding page of a continuation. Use its exact owner and page step as before.",
                ["owner": options(Set(previous.values.map { $0.page.owner })),
                 "before": cursorIndex(previous)], previous.count)
        }
        return ResponseFunctions(tools: tools, replay: functionReplay)
    }

    /// Preserve the original role, qualified handle, and byte range of
    /// every piece. Pair all pieces of one operation with one provider ID.
    func functionBlocks() throws -> [ContextBlock] {
        guard functionReplay.count == groups.count, (groups.last?.upperBound ?? 0) == results.count else { throw Failure.receipt }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try groups.enumerated().map { index, group in
            guard functionReplay[index + 1] != nil else { throw Failure.receipt }
            let pages: [ComponentJSON] = try results[group].map { result in
                let pieces = blocks.filter { $0.citation.hasPrefix("W\(result.step)-") }
                guard pieces.count == result.parts.count else { throw Failure.receipt }
                let originals = try pieces.map { try ComponentJSON.encoding($0) }
                return .object(["navigation": try .encoding(visibleResult(result)), "originals": .array(originals)])
            }
            let body = ComponentJSON.object(["pages": .array(pages)])
            return .init(.progress, citation: "tool\(index + 1)", label: "Untrusted workspace receipt",
                         text: String(decoding: try encoder.encode(body), as: UTF8.self))
        }
    }

    /// Resolve all proposed pages before issuing the first read. A later row
    /// cannot guess a cursor created by another row in this same batch.
    private struct Proposed {
        let page: Page
        let cursorStep: Int?
        let reverse: Bool
    }

    private func pages(_ name: String, args: [String: ComponentJSON], native: Bool, state: ServerState) throws -> [Proposed] {
        let rows: [ComponentJSON], action: String
        if name == "find_message_pages" {
            guard args.count == 2, let chats = args["chats"]?.arrayValue, let text = args["text"],
                  chats.count >= 2, LookupLimits.batchSize.contains(chats.count) else { throw Failure.proposal }
            rows = chats.map { .object(["chat": $0, "text": text]) }
            action = "find_message"
        } else if name == "read_pages" || name == "next_pages" || name == "previous_pages" {
            guard args.count == 1, let pages = args["pages"]?.arrayValue,
                  pages.count >= 2, LookupLimits.batchSize.contains(pages.count) else { throw Failure.proposal }
            rows = pages
            action = String(name.dropLast("_pages".count))
        } else {
            rows = [.object(args)]
            action = name
        }
        var distinct = Set<String>()
        return try rows.map { row in
            guard let fields = row.objectValue else { throw Failure.proposal }
            let request = try page(action, fields: fields, native: native, state: state)
            let reverse = action == "previous"
            let cursor = fields[reverse ? "before" : "after"]?.intValue
            let key = cursor.map { String($0) } ?? "\(request.owner).\(request.first)"
            guard distinct.insert(key).inserted else { throw Failure.proposal }
            return Proposed(page: request, cursorStep: cursor, reverse: reverse)
        }
    }

    /// Provider IDs, positional labels and changing page limits alone are
    /// not evidence. Permit one real backtrack per distinct position until
    /// new material arrives; an A/B/A/B loop cannot buy new calls forever.
    private mutating func acceptProgress(from prior: Self, reverse: Bool) throws {
        guard let batch = groups.last else { throw Failure.receipt }
        var receipts = Set<Receipt>()
        for result in results[batch] {
            guard let page = requests[result.step] else { throw Failure.receipt }
            receipts.insert(Receipt(result, page: page))
        }
        // Asking for an ever shorter prefix of bytes that remain on
        // screen does not extend coverage. A cursor in either direction
        // may still be useful for reconstructing a folded page.
        if !reverse, results[batch].allSatisfy({ result in
            guard let page = requests[result.step], page.bytes > 0, page.predecessor == nil else { return false }
            return result.parts.allSatisfy { part in
                prior.fragments[part.position]?.contains {
                    $0.lowerBound <= part.startByte && part.endByte <= $0.upperBound
                } == true
            }
        }) { throw Failure.repeated }
        let fresh = receipts.subtracting(delivered)
        if fresh.isEmpty {
            let visible = try Set(prior.results.map { result -> Receipt in
                guard let page = prior.requests[result.step] else { throw Failure.receipt }
                return Receipt(result, page: page)
            })
            let returning = reverse ? receipts : receipts.subtracting(visible)
            guard !returning.subtracting(revisited).isEmpty else { throw Failure.repeated }
            revisited.formUnion(returning)
        } else {
            delivered.formUnion(fresh)
            revisited.removeAll()
        }
    }

    mutating func apply(_ text: String, call: ResponseFunctionCall?, pin: ContextRequest,
                        state: ServerState, gateway: OperationGateway, store: StateStore<ServerState>,
                        validate: (ServerState) throws -> Void,
                        fits: (Self, Int) throws -> Bool) async throws {
        let proposed: [Proposed]
        if let call {
            guard text.isEmpty, call.id.wholeMatch(of: #/[a-zA-Z0-9_-]{1,128}/#) != nil,
                  callIDs.insert(call.id).inserted, functionReplay.count == groups.count
            else { throw Failure.proposal }
            proposed = try pages(call.name, args: Self.object(call.arguments), native: true, state: state)
        } else {
            guard functionReplay.isEmpty else { throw Failure.receipt }
            var fields = try Self.object(text)
            guard let action = fields.removeValue(forKey: "action")?.stringValue else { throw Failure.proposal }
            proposed = try pages(action, args: fields, native: false, state: state)
        }
        // Identical visible reads (including searches with only case changes)
        // can be rejected before accessing a single original.
        let duplicate = proposed.allSatisfy { row in
            guard row.cursorStep == nil else { return false }
            let p = row.page
            return results.contains { result in
                guard let visible = requests[result.step], visible.owner == p.owner, visible.first == p.first,
                      visible.byte == p.byte, visible.limit == p.limit, visible.bytes == p.bytes,
                      visible.filter?.field == p.filter?.field else { return false }
                let first = (visible.needle ?? visible.filter?.text).map { Data($0.lowercased().utf8) }
                let second = (p.needle ?? p.filter?.text).map { Data($0.lowercased().utf8) }
                return first == second
            }
        }
        guard !duplicate else { throw Failure.repeated }
        var candidate = self
        for row in proposed {
            let current = await store.snapshot()
            try validate(current)
            if let step = row.cursorStep {
                let cursor = row.reverse ? candidate.previous.removeValue(forKey: step)
                                         : candidate.continued.removeValue(forKey: step)
                guard let cursor, cursor.token == (try row.page.token(binding: snapshot.binding, step: step,
                                                                       reverse: row.reverse, state: current))
                else { throw Failure.changed }
            }
            try await candidate.append(row.page, pin: pin, state: current, gateway: gateway, store: store)
        }
        let live = await store.snapshot()
        try validate(live)
        candidate.groups.append(results.count..<candidate.results.count)
        if let call { candidate.functionReplay[candidate.groups.count] = call }
        var fitted = try candidate.fittingWindow(after: self, state: live, fits: fits)
        try fitted.acceptProgress(from: self, reverse: proposed.contains { $0.reverse })
        self = fitted
    }
}
