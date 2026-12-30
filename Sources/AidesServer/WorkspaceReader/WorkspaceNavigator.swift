import AidesCore
import AidesExecution
import Foundation

/// One attempt's navigation over a host-approved snapshot. Only issued
/// aliases and requested pages may enter the model's reference data.
struct WorkspaceNavigator: Sendable {
    enum Failure: Error { case proposal, limit, changed, receipt }

    // Page granularity only. The reviewed addresses, byte cap, cursor,
    // aggregate operation count and model input budget remain independent.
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
    private var groups = [Range<Int>]()
    private var continued = [Int: (page: Page, token: String)]()
    private var readRequests = [Int: Page]()
    private var complete = [String: Set<Int>]()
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

        func token(binding: String, step: Int, state: ServerState) throws -> String {
            var parts = [binding, owner, String(first), String(byte), String(limit), String(bytes), String(step)]
            if let filter { parts += [filter.field.rawValue, filter.text] }
            if let needle { parts += ["find_message", needle] }
            let digest = try TaskBasis.fingerprint(parts)
            return try WorkspaceSourceAuth(state).cursor(offset: first, digest: digest)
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

    /// Native calls supply all declared fields. Only the single-page
    /// textual protocol accepts defaults for an omitted limit or byte count.
    private func page(_ action: String, fields: [String: ComponentJSON],
                      native: Bool, state: ServerState) throws -> Page {
        var fields = fields
        if action == "next" {
            guard fields.count == 2, let step = fields["after"]?.intValue,
                  let cursor = continued[step], cursor.page.owner == fields["owner"]?.stringValue,
                  cursor.token == (try cursor.page.token(binding: snapshot.binding, step: step, state: state))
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
                                  endByte: end, more: partial))
        sources.insert(source)
        blocks.append(.init(.reference, citation: "W\(result.step)-\(index + 1)",
            label: "\(position) \(source.position) UTF-8 [\(start),\(end)) \(partial ? "continues" : "end")", text: piece))
        if partial { return end }
        complete[result.owner, default: []].insert(index + 1)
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
        // toward coverage. Native search always follows a catalog receipt.
        if !functionReplay.isEmpty, let entry = snapshot.entries.first(where: { $0.handle == page.owner }) {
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
            sources.insert(hit.source)
            let full = start == 0 && end == bytes.count
            if full { complete[page.owner, default: []].insert(hit.index + 1) }
            blocks.append(.init(.reference, citation: "W\(result.step)-\(hit.index + 1)",
                label: "\(position) \(role) UTF-8 [\(start),\(end)) \(full ? "complete" : "excerpt")", text: piece))
        }
        return next.map { ($0, 0) }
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
        guard LookupLimits.permitsRead(after: results.count) else { throw Failure.limit }
        let step = results.count + 1
        var result = Result(step: step, owner: page.owner)
        let next: (Int, Int)?
        if let needle = page.needle {
            next = try await search(page, needle: needle, result: &result, pin: pin, state: state,
                                    gateway: gateway, store: store)
        } else if page.bytes > 0 {
            readRequests[step] = page
            next = try await originals(page, result: &result, pin: pin, state: state, gateway: gateway, store: store)
        } else {
            next = try directory(page, result: &result)
        }
        try record(&result, page: page, next: next, state: state)
    }

    private mutating func record(_ result: inout Result, page: Page, next: (Int, Int)?, state: ServerState) throws {
        let step = result.step
        if let (first, byte) = next {
            let cursor = Page(owner: page.owner, first: first, byte: byte, limit: page.limit, bytes: page.bytes,
                              filter: page.filter, needle: page.needle)
            continued[step] = (cursor, try cursor.token(binding: snapshot.binding, step: step, state: state))
            result.next = true
        }
        coverage(&result)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        blocks.append(.init(.progress, citation: "NAV\(step)", label: "Untrusted workspace navigation data",
                            text: String(decoding: try encoder.encode(result), as: UTF8.self)))
        results.append(result)
    }

    /// Fit only the new pages. No second gateway read, new proposal or change
    /// to prior evidence. Preserve the requested cursor shape on continuation.
    func fittingOriginals(after prior: Self, state: ServerState,
                          fits: (Self) throws -> Bool) throws -> Self {
        let pages = results.dropFirst(prior.results.count)
        guard !pages.isEmpty, pages.allSatisfy({ readRequests[$0.step] != nil && !$0.parts.isEmpty })
        else { throw ModelExecutionError.inputLimit }
        var lower = 4, upper = pages.compactMap { readRequests[$0.step]?.bytes }.max() ?? 0
        var best: Self?
        while lower <= upper {
            try Task.checkCancellation()
            let cap = (lower + upper) / 2
            var trial = self
            trial.results = prior.results
            trial.blocks = prior.blocks
            trial.sources = prior.sources
            trial.complete = prior.complete
            for page in pages {
                try trial.repack(page, from: blocks, cap: cap, state: state)
            }
            if try fits(trial) {
                best = trial
                lower = cap + 1
            } else { upper = cap - 1 }
        }
        guard let best else { throw ModelExecutionError.inputLimit }
        return best
    }

    private mutating func repack(_ original: Result, from fetched: [ContextBlock], cap: Int,
                                 state: ServerState) throws {
        let step = original.step
        guard let page = readRequests[step], page.owner == original.owner,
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
        continued[step] = nil
        try record(&result, page: page, next: next, state: state)
    }

    mutating func apply(_ text: String, pin: ContextRequest, state: ServerState,
                        gateway: OperationGateway, store: StateStore<ServerState>) async throws {
        guard functionReplay.isEmpty, LookupLimits.permitsCall(after: results.count) else { throw Failure.limit }
        var fields = try Self.object(text)
        guard let action = fields.removeValue(forKey: "action")?.stringValue else { throw Failure.proposal }
        let request = try page(action, fields: fields, native: false, state: state)
        var candidate = self
        if let step = fields["after"]?.intValue { candidate.continued.removeValue(forKey: step) }
        try await candidate.append(request, pin: pin, state: state, gateway: gateway, store: store)
        self = candidate
    }
}

extension WorkspaceNavigator {
    func offersCatalog(remaining: Int) -> Bool {
        remaining > 0 && results.count < LookupLimits.readsPerAttempt && LookupLimits.permitsCall(after: groups.count)
    }

    /// This menu is a projection of the previous validated receipts. No
    /// undisclosed handle, database identifier, count or label is inspected.
    func functions(remaining: Int) -> ResponseFunctions {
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
        let available = LookupLimits.readsPerAttempt - results.count
        func pageTool(_ name: String, _ description: String, _ fields: [String: JSON], _ capacity: Int) {
            add(name, description, fields)
            let n = min(available, capacity, LookupLimits.batchSize.upperBound)
            guard n >= 2 else { return }
            let item: JSON = .object(["type": .string("object"), "additionalProperties": .bool(false),
                "properties": .object(fields), "required": .array(fields.keys.sorted().map(JSON.string))])
            let pages: JSON = .object(["type": .string("array"), "items": item,
                                       "minItems": .number(2), "maxItems": .number(Double(n))])
            add(name + "_pages", "In one call select 2–\(n) distinct pages in order. \(description)", ["pages": pages])
        }
        if offersCatalog(remaining: remaining) {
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
                let capacity = min(available, listed.count, LookupLimits.batchSize.upperBound)
                if capacity >= 2 {
                    let chats: JSON = .object(["type": .string("array"), "items": options(listed),
                        "minItems": .number(2), "maxItems": .number(Double(capacity))])
                    add("find_message_pages", "Find the same literal text (1-256 UTF-8 bytes, ignoring case) in 2-\(capacity) distinct listed chats. Each chat costs one page even without hits. Each page shows the span searched, up to 8 matching positions and only the first excerpt. Use next to continue searching or read for originals. Unsearched chats and other wordings remain unchecked.",
                        ["chats": chats, "text": .object(["type": .string("string")])])
                }
            }
            if !continued.isEmpty {
                let steps = continued.keys.sorted().map { JSON.number(Double($0)) }
                pageTool("next", "Continue a partial directory, search or message using its exact owner and page step as after.",
                    ["owner": options(Set(continued.values.map { $0.page.owner })),
                     "after": .object(["type": .string("integer"), "enum": .array(steps)])], continued.count)
            }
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
                return .object(["navigation": try .encoding(result), "originals": .array(originals)])
            }
            let body = ComponentJSON.object(["pages": .array(pages)])
            return .init(.progress, citation: "tool\(index + 1)", label: "Untrusted workspace receipt",
                         text: String(decoding: try encoder.encode(body), as: UTF8.self))
        }
    }

    /// Resolve all proposed pages before issuing the first read. A later row
    /// cannot guess a cursor created by another row in this same batch.
    private func pages(_ call: ResponseFunctionCall, state: ServerState) throws -> [(Page, Int?)] {
        guard call.id.wholeMatch(of: #/[a-zA-Z0-9_-]{1,128}/#) != nil,
              !functionReplay.values.contains(where: { $0.id == call.id }) else { throw Failure.proposal }
        let args = try Self.object(call.arguments)
        let rows: [ComponentJSON], action: String
        if call.name == "find_message_pages" {
            guard args.count == 2, let chats = args["chats"]?.arrayValue, let text = args["text"],
                  chats.count >= 2, LookupLimits.batchSize.contains(chats.count) else { throw Failure.proposal }
            // Reuse the single literal validator, the batch's distinct-owner
            // check and atomic commit. No query expansion or inferred chat.
            rows = chats.map { .object(["chat": $0, "text": text]) }
            action = "find_message"
        } else if call.name == "read_pages" || call.name == "next_pages" {
            guard args.count == 1, let pages = args["pages"]?.arrayValue,
                  pages.count >= 2, LookupLimits.batchSize.contains(pages.count) else { throw Failure.proposal }
            rows = pages
            action = call.name == "read_pages" ? "read" : "next"
        } else {
            rows = [.object(args)]
            action = call.name
        }
        guard results.count + rows.count <= LookupLimits.readsPerAttempt else { throw Failure.limit }
        var distinct = Set<String>()
        return try rows.map { row in
            guard let fields = row.objectValue else { throw Failure.proposal }
            let request = try page(action, fields: fields, native: true, state: state)
            let after = fields["after"]?.intValue
            let key = after.map { String($0) } ?? "\(request.owner).\(request.first)"
            guard distinct.insert(key).inserted else { throw Failure.proposal }
            return (request, after)
        }
    }

    mutating func apply(_ call: ResponseFunctionCall, pin: ContextRequest, state: ServerState,
                        gateway: OperationGateway, store: StateStore<ServerState>,
                        validate: (ServerState) throws -> Void) async throws -> [Result] {
        guard (groups.last?.upperBound ?? 0) == results.count,
              LookupLimits.permitsCall(after: groups.count) else { throw Failure.limit }
        let requests = try pages(call, state: state)
        var candidate = self
        for (page, after) in requests {
            let current = await store.snapshot()
            try validate(current)
            if let after {
                guard let cursor = candidate.continued.removeValue(forKey: after),
                      cursor.token == (try page.token(binding: snapshot.binding, step: after, state: current))
                else { throw Failure.changed }
            }
            try await candidate.append(page, pin: pin, state: current, gateway: gateway, store: store)
        }
        try validate(await store.snapshot())
        let indices = results.count..<candidate.results.count
        candidate.groups.append(indices)
        candidate.functionReplay[candidate.groups.count] = call
        self = candidate
        return Array(results[indices])
    }
}
