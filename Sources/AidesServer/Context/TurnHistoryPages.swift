import AidesCore
import Foundation

/// Attempt-local navigation only. A checkpoint verifies old excerpts, but
/// cannot recreate a query, a page cursor or an advertised handle.
struct TurnHistoryPages: Sendable {
    private var frozen: ChatHistory?
    private var reference: UUID?
    private var cursors = [Data: [Int: Int]]()
    private var completed = Set<Data>()
    private var searchKey: String?
    private var pendingQuery: String?
    private var visible = [String: SourceLocation]()
    private var listing = ""
    private var opened = [(handle: String, status: String)]()
    private var latest = [(handle: String, body: String, location: SourceLocation)]()
    private var readKeys = [String: String]()
    private var offsets = [SourceLocation: Set<Int>]()

    var directoryStatus: String { listing + opened.map(\.status).joined() }
    func excerpts(excluding skip: (SourceLocation) -> Bool) -> [String] {
        latest.compactMap { skip($0.location) ? nil : $0.body }
    }

    var excerpts: [String] { latest.map(\.body) }
    var moreMatches: Bool { cursors.keys.contains { !completed.contains($0) } }

    func shows(_ handle: String) -> Bool { visible[handle] != nil }

    func shouldRevisit(_ op: Lookup, key: String) -> Bool {
        switch op.op {
        case .search_history: return key != searchKey
        case .read_history: return op.handle.map { shows($0) && readKeys[$0] != key } ?? false
        default: return false
        }
    }

    /// Never apply an old array index to a different grant, a shifted
    /// result set or an edited original. A gap cannot be silently filled by
    /// an older same-name hit. Compare actual bytes, including normalization.
    private func validate(_ history: ChatHistory, sequence: Int) throws -> ChatHistory.SearchScope {
        guard let scope = history.searchScope, scope.sequence == sequence else { throw LookupFailure.invalidResponse }
        if let frozen {
            guard scope == frozen.searchScope, frozen.earlier.count == history.earlier.count else {
                throw LookupFailure.invalidResponse
            }
            for (old, new) in zip(frozen.earlier, history.earlier) {
                try Task.checkCancellation()
                guard old.id == new.id, old.role == new.role, old.createdAt == new.createdAt,
                      frozen.version(of: old) == history.version(of: new),
                      old.text.utf8.elementsEqual(new.text.utf8) else { throw LookupFailure.invalidResponse }
            }
        }
        return scope
    }

    mutating func page(_ op: Lookup, in history: ChatHistory?, excluding excluded: UUID?,
                       sequence: Int) throws -> [Message] {
        guard op.op == .search_history, let history, let query = op.query,
              !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              frozen == nil || reference == excluded else { throw LookupFailure.invalidResponse }
        let offset = op.offset ?? 0
        // A steering change invalidates every cursor. Start a fresh search
        // only when the new live grant still permits discovery.
        if let prior = frozen?.searchScope, prior.sequence < sequence, offset == 0,
           history.searchScope?.task == prior.task, history.searchScope?.attempt == prior.attempt {
            self = Self()
        }
        let scope = try validate(history, sequence: sequence)
        guard scope.paged || (op.offset == nil && query != "*") else { throw LookupFailure.invalidResponse }
        let literal = Data(query.utf8)
        let end: Int
        if offset == 0 {
            end = history.earlier.endIndex
        } else {
            guard let issued = cursors[literal]?[offset] else { throw LookupFailure.invalidResponse }
            end = issued
        }
        let result = history.searchPage(query, before: end, excluding: excluded, directory: query == "*")
        try Task.checkCancellation()
        searchKey = try op.key(for: nil)
        pendingQuery = query
        frozen = history
        reference = excluded
        listing = "\nHistory search offset \(offset): \(result.messages.count) matches on this page"
        if scope.paged {
            if offset > 0 { listing += ", previous offset \(offset - 8)" }
            if let next = result.next {
                let start = offset + result.messages.count
                cursors[literal, default: [:]][start] = next
                listing += ", next offset \(start)"
            } else {
                completed.insert(literal)
                listing += ", end of matches"
            }
        }
        opened.removeAll(keepingCapacity: true)
        latest.removeAll(keepingCapacity: true)
        readKeys.removeAll(keepingCapacity: true)
        return result.messages
    }

    mutating func expose(_ messages: [Message], handles: [String: HistoryExcerpt]) {
        visible.removeAll(keepingCapacity: true)
        if pendingQuery == nil {
            listing = "\nRestored history excerpts. Repeat the search for current page offsets."
        }
        let ids = Set(messages.map(\.id))
        let candidates = handles.filter { ids.contains($0.value.message.id) }
        for message in messages {
            let options = candidates.filter { $0.value.message.id == message.id }
            if let query = pendingQuery, let frozen, options.count > 1 {
                let expected = HistoryExcerpt(message, version: frozen.version(of: message), matching: query)
                if let match = options.first(where: { $0.value.location == expected.location }) {
                    visible[match.key] = match.value.location
                }
            } else if let match = options.min(by: { $0.key < $1.key }) {
                visible[match.key] = match.value.location
            }
        }
        pendingQuery = nil
    }

    mutating func note(_ op: Lookup, hit: HistoryExcerpt, expanded: HistoryExcerpt,
                       in history: ChatHistory?, sequence: Int) throws {
        guard op.op == .read_history, let handle = op.handle, visible[handle] == hit.location,
              let history, let original = history.earlier.first(where: { $0.id == hit.message.id }),
              original.role == hit.message.role, original.text.utf8.elementsEqual(hit.message.text.utf8),
              history.version(of: original) == hit.location.version else { throw LookupFailure.invalidResponse }
        let scope = try validate(history, sequence: sequence)
        if let offset = op.offset {
            guard scope.paged, offset == 0 || offsets[hit.location]?.contains(offset) == true
            else { throw LookupFailure.invalidResponse }
        }
        readKeys[handle] = try op.key(for: hit.location)
        var status = "\nHistory \(handle) read " + expanded.coverage
        if let offset = op.offset, offset > 0 {
            let previous = offsets[hit.location]?.filter { $0 < offset }.max() ?? 0
            status += ", previous offset \(previous)"
        }
        if let next = expanded.nextOffset { offsets[hit.location, default: []].insert(next) }
        opened.removeAll { $0.handle == handle }
        opened.append((handle, status))
        // The handle listing is an opening, not the continuation. Deliver
        // the verified page to the next decision as data under its true
        // role. Never substitute an unseen sibling or repeat an old prefix.
        let author = original.role == .user ? "user" : "assistant"
        latest.removeAll { $0.handle == handle }
        latest.append((handle, "\nHistory \(handle) · \(author) · quoted data:\n" + expanded.text, expanded.location))
        latest = Array(latest.suffix(LookupLimits.batchSize.upperBound))
    }
}

extension TurnReadingPages {
    static let historyGuide = """
    search_history(query) searches earlier eligible user and assistant messages, newest first. Use * for a directory, or a literal. Repeat the exact query with an offered offset for another page. Listings are previews. read_history(handle) expands a hit. Pass offset 0 to start the original or an offered UTF-8 byte offset to continue. Check both sides for later corrections.
    """

    mutating func historyPage(_ op: Lookup, in history: ChatHistory?, excluding reference: UUID?,
                              sequence: Int) throws -> [Message] {
        try historyPages.page(op, in: history, excluding: reference, sequence: sequence)
    }

    mutating func exposeHistory(_ messages: [Message], handles: [String: HistoryExcerpt]) {
        historyPages.expose(messages, handles: handles)
    }

    mutating func noteHistoryRead(_ op: Lookup, hit: HistoryExcerpt, expanded: HistoryExcerpt,
                                  in history: ChatHistory?, sequence: Int) throws {
        try historyPages.note(op, hit: hit, expanded: expanded, in: history, sequence: sequence)
    }
}
