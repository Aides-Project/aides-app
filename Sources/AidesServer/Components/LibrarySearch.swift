import AidesCore
import Darwin
import Foundation
import Synchronization
import SQLite3

struct Passage: Sendable, Codable, Hashable {
    let location: SourceLocation
    let name: String
    let text: String
    var missingPages: String?
    var searchable: String { name + " " + text }
}

struct LibrarySearch {
    let hits: [Passage]
    let degraded: Bool
    let total: Int

    // Build the ranking corpus only from authorized partitions. Global BM25 statistics
    // would allow another Area's documents to influence even the order of results.
    init(_ query: String, in passages: [Passage], limit: Int = 8, index: LibraryPartition? = nil,
         passageOffset: Int? = nil) {
        // A paged lookup already receives one validated document. Rank the
        // whole document; the preview cap belongs to aggregate callers.
        let corpus = passageOffset == nil ? Array(passages.prefix(2000)) : passages
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
        guard !phrase.isEmpty, !corpus.isEmpty else { hits = []; total = 0; degraded = false; return }
        let page = Self.pageNumber(phrase)
        let exact = corpus.indices.filter { corpus[$0].searchable.localizedCaseInsensitiveContains(phrase) }
        let ranked = Self.bm25(phrase, corpus, index: index, paged: passageOffset != nil)
        degraded = ranked == nil
        let fallback = passageOffset == nil ? 300 : corpus.count
        let lexical = ranked ?? corpus.indices.prefix(fallback).filter { ContextBuilder.score(phrase, in: corpus[$0].searchable) > 0 }
        var scores: [Int: Double] = [:]
        if let page {
            for i in corpus.indices where corpus[i].location.position.hasPrefix("p. \(page) ") {
                scores[i] = 1
            }
        }
        for list in [exact, lexical] {
            for (rank, index) in list.enumerated() { scores[index, default: 0] += 1 / Double(61 + rank) }
        }
        var counts = [UUID: Int]()
        var selected: [Passage] = []
        let matches = Set(exact)
        let order = scores.keys.sorted { a, b in
            if scores[a] != scores[b] { return (scores[a] ?? 0) > (scores[b] ?? 0) }
            if matches.contains(a) != matches.contains(b) { return matches.contains(a) }
            if corpus[a].location.version != corpus[b].location.version {
                return corpus[a].location.version > corpus[b].location.version
            }
            return a < b
        }
        // A document search may revisit any matched passage. Keep the
        // three-hit preview per document for non-paged callers.
        var count = 0
        for i in order {
            let item = corpus[i]
            if let page, item.name.lowercased().hasSuffix(".pdf"),
               !item.location.position.hasPrefix("p. \(page) ") { continue }
            if let passageOffset {
                if count >= passageOffset, selected.count < min(limit, 3) { selected.append(item) }
                count += 1
                continue
            }
            if counts[item.location.id, default: 0] >= 3 { continue }
            counts[item.location.id, default: 0] += 1
            selected.append(item)
            if selected.count >= limit { break }
        }
        hits = selected
        total = passageOffset == nil ? selected.count : count
    }

    private static func pageNumber(_ query: String) -> Int? {
        let page = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let match = page.wholeMatch(of: /(?:page|p\.)\s*([1-9]\d{0,2})/) { return Int(match.1) }
        if let match = page.wholeMatch(of: /第?\s*([1-9]\d{0,2})\s*页/) { return Int(match.1) }
        return nil
    }

    static func tokens(_ text: String, query: Bool) -> [String] {
        let normalized = text.precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).lowercased()
        var parts = [String]()
        var word = ""
        var han = [Character]()
        func flush() {
            if !word.isEmpty {
                parts.append(word)
                if word.contains("_") { parts += word.split(separator: "_").map(String.init) }
                word = ""
            }
            if !query || han.count == 1 { parts += han.map(String.init) }
            for (a,b) in zip(han, han.dropFirst()) { parts.append(String([a,b])) }
            han.removeAll(keepingCapacity: true)
        }
        for ch in normalized {
            if ch.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) {
                if !word.isEmpty { flush() }
                han.append(ch)
            } else if ch.isLetter || ch.isNumber || ch == "_" {
                if !han.isEmpty { flush() }
                word.append(ch)
            } else { flush() }
        }
        flush()
        return parts.filter { !$0.isEmpty && $0.utf8.count <= 128 }
    }

    // A document ID identifies exactly one immutable imported version. An index can
    // rank only its own row numbers. It can never supply model-visible evidence.
    private static func sqlitePath(_ url: URL) -> String {
        // Darwin shortens these system aliases even for resolvingSymlinksInPath.
        // Keep no-follow protection for all user-controlled components.
        let path = url.path
        return path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    static func buildIndex(_ corpus: [Passage], at url: URL, for partition: LibraryPartition) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(sqlitePath(url), &db, flags, nil) == SQLITE_OK else { return false }
        guard fill(db, corpus),
              sqlite3_exec(db, "CREATE TABLE partition(identity TEXT NOT NULL)", nil, nil, nil) == SQLITE_OK else { return false }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        return sqlite3_prepare_v2(db, "INSERT INTO partition VALUES (?)", -1, &statement, nil) == SQLITE_OK &&
            sqlite3_bind_text(statement, 1, partition.identity, -1, transient) == SQLITE_OK &&
            sqlite3_step(statement) == SQLITE_DONE
    }

    private static func matches(_ db: OpaquePointer?, partition: LibraryPartition) -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT identity FROM partition", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0),
              String(cString: bytes) == partition.identity else { return false }
        return sqlite3_step(statement) == SQLITE_DONE
    }

    private static func fill(_ db: OpaquePointer?, _ corpus: [Passage]) -> Bool {
        guard sqlite3_exec(db, "CREATE VIRTUAL TABLE docs USING fts5(tokens); BEGIN", nil, nil, nil) == SQLITE_OK else { return false }
        var insert: OpaquePointer?
        defer { sqlite3_finalize(insert) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_prepare_v2(db, "INSERT INTO docs(rowid,tokens) VALUES (?,?)", -1, &insert, nil) == SQLITE_OK else { return false }
        for (i, item) in corpus.enumerated() {
            if Task.isCancelled { return false }
            let words = tokens(item.searchable, query: false).joined(separator: " ")
            sqlite3_bind_int64(insert, 1, Int64(i))
            sqlite3_bind_text(insert, 2, words, -1, transient)
            guard sqlite3_step(insert) == SQLITE_DONE else { return false }
            sqlite3_reset(insert)
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { return false }
        return true
    }

    static func hasIndex(_ partition: LibraryPartition) -> Bool {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW
        var info = stat()
        let path = sqlitePath(partition.url)
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 &&
            sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK && matches(db, partition: partition) &&
            sqlite3_exec(db, "SELECT rowid FROM docs LIMIT 1", nil, nil, nil) == SQLITE_OK
    }

    /// A hint only, scoped to the current grant. Require at least two
    /// distinct terms on the same row before opening an untitled match.
    /// An explicit comparison may also identify an exact leading heading.
    /// Never return bytes from the index or build a missing index here.
    static func suggests(_ terms: [String], in partition: LibraryPartition, heading: [String] = []) -> Bool {
        guard terms.count >= 2 else { return false }
        var db: OpaquePointer?, info = stat()
        defer { sqlite3_close(db) }
        let path = sqlitePath(partition.url)
        guard lstat(path,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              sqlite3_open_v2(path,&db,SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW,nil) == SQLITE_OK,
              matches(db,partition:partition) else { return false }
        var seen = Set<Int>()
        for word in terms {
            guard !Task.isCancelled, let hits = rank(db,terms:[word],count:2000) else { return false }
            if !seen.isDisjoint(with:hits) { return true }
            seen.formUnion(hits)
        }
        guard !heading.isEmpty, !Task.isCancelled else { return false }
        // FTS row zero starts with the filename followed by the first passage.
        // Require the entire phrase at the start, not one matching word.
        return rank(db,terms:heading,count:2000,leadingPhrase:true)?.contains(0) == true
    }

    private static func bm25(_ query: String, _ corpus: [Passage], index: LibraryPartition?, paged: Bool) -> [Int]? {
        let all = tokens(query, query: true)
        let terms = paged ? all : Array(all.prefix(48))
        guard !terms.isEmpty else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        if let index {
            let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW
            var info = stat()
            if lstat(sqlitePath(index.url), &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
               sqlite3_open_v2(sqlitePath(index.url), &db, flags, nil) == SQLITE_OK, matches(db, partition: index),
               let rows = rank(db, terms: terms, count: corpus.count, paged: paged) { return rows }
            sqlite3_close(db)
            db = nil
        }
        guard sqlite3_open(":memory:", &db) == SQLITE_OK, fill(db, corpus) else { return nil }
        return rank(db, terms: terms, count: corpus.count, paged: paged)
    }

    private static func rank(_ db: OpaquePointer?, terms: [String], count: Int, leadingPhrase: Bool = false,
                             paged: Bool = false) -> [Int]? {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var cursor: OpaquePointer?
        defer { sqlite3_finalize(cursor) }
        let sql = "SELECT rowid FROM docs WHERE docs MATCH ? ORDER BY bm25(docs),rowid LIMIT ?"
        guard sqlite3_prepare_v2(db, sql, -1, &cursor, nil) == SQLITE_OK else { return nil }
        let expression = leadingPhrase ? "^\"" + terms.joined(separator:" ") + "\"" :
            terms.map { "\"" + $0 + "\"" }.joined(separator: " OR ")
        sqlite3_bind_text(cursor, 1, expression, -1, transient)
        sqlite3_bind_int64(cursor, 2, paged ? Int64(count) : 100)
        var result: [Int] = []
        while true {
            switch sqlite3_step(cursor) {
            case SQLITE_ROW:
                let row = Int(sqlite3_column_int64(cursor, 0))
                guard (0..<count).contains(row) else { return nil }
                result.append(row)
            case SQLITE_DONE: return result
            default: return nil
            }
        }
    }
}

struct RecordFilter: Codable, Sendable {
    enum Operation: String, Codable, Sendable { case rows, count, sum, group }
    let operation: Operation
    let field: String
    let equals: String?
    func apply(to text: String) throws -> String { try page(in: text, offset: 0).value }

    func page(in text: String, offset: Int, paged: Bool = true) throws -> (value: String, total: Int) {
        // The authorized import is bounded and digest-checked by ComponentRead.
        // Scan the complete table, retaining only this page or the aggregate.
        let invalid = StorageError("Use a simple CSV table with a valid field.")
        let lines = text.split(whereSeparator: \.isNewline)
        guard offset >= 0, !text.contains("\""), paged || lines.count <= 5001,
              let head = lines.first?.split(separator: ",", omittingEmptySubsequences: false),
              Set(head).count == head.count, let index = head.firstIndex(of: Substring(field)) else { throw invalid }
        var count = 0
        var sum = 0.0
        var groups = [Substring: Int]()
        var page = [String]()
        for line in lines.dropFirst() {
            try Task.checkCancellation()
            let cells = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cells.count == head.count else { throw invalid }
            let value = cells[index]
            if let equals, value != equals { continue }
            switch operation {
            case .rows:
                if count >= offset, page.count < 20 { page.append(String(line)) }
            case .count: break
            case .sum:
                guard let number = Double(value), number.isFinite else { throw StorageError("Expected a numeric field.") }
                sum += number
            case .group: groups[value, default: 0] += 1
            }
            count += 1
        }
        switch operation {
        case .count: return (String(count), 1)
        case .sum: return (String(sum), 1)
        case .group:
            count = groups.count
            page = groups.keys.sorted().dropFirst(offset).prefix(20).map { String($0) + ": " + String(groups[$0] ?? 0) }
        case .rows: break
        }
        var result = ""
        for line in page {
            let separator = result.isEmpty ? "" : "\n"
            if result.utf8.count + separator.utf8.count + line.utf8.count > 8192 {
                guard paged else { throw StorageError("Narrow the table query.") }
                // Preserve a first oversized row as one verified item. It can
                // then be paged in the tool document without losing a suffix.
                if !result.isEmpty { break }
            }
            result += separator + line
        }
        return (result, count)
    }
}

extension ComponentRegistry {
    func file(_ id: UUID) -> URL { data.appending(path: "Libraries/" + id.uuidString) }

}
extension Passage {
    var recognized: Bool { location.position.contains(" · OCR-") }
    var displayPosition: String {
        let label = location.position.replacingOccurrences(of: #" · OCR-[a-f0-9]{16} · "#, with: " · OCR · ", options: .regularExpression)
        guard let missingPages else { return label }
        return label + " · No readable text on p. " + missingPages
    }

    /// Only immutable PDF parsing is shared, never a read grant or a hit list.
    /// Consumers must still present and re-verify the original bytes on every read.
    private struct Cached: Sendable {
        let identity: String
        let expires: ContinuousClock.Instant
        let parts: [Passage]
    }
    private static let recent = Mutex<[Cached]>([])

    static func parse(_ doc: LibraryDocument, bytes: Data) throws -> [Passage] {
        try Task.checkCancellation()
        guard doc.name.lowercased().hasSuffix(".pdf") else {
            guard let text = String(data: bytes, encoding: .utf8), !text.contains("\0") else {
                throw StorageError("Expected UTF-8 text.")
            }
            return try slice(doc, pages: [(text,"")], pdf: false)
        }
        guard LocalImport.digest(bytes) == doc.digest else { throw StorageError("The library copy changed. Import it again.") }
        let key = try TaskBasis.fingerprint(doc)
        if let cached = recent.withLock({ entries -> [Passage]? in
            entries.removeAll { $0.expires <= .now }
            return entries.first { $0.identity == key }?.parts
        }) { return cached }
        let pages = try DocumentPages.library(bytes)
        let result = try slice(doc, pages: pages, pdf: true)
        if result.contains(where: \.recognized), result.reduce(0,{ $0+$1.text.utf8.count }) <= 1 << 20 {
            recent.withLock { entries in
                entries.removeAll { $0.identity == key || $0.expires <= .now }
                if entries.count >= 4 { entries.removeFirst() }
                entries.append(.init(identity: key, expires: .now + .seconds(90), parts: result))
            }
        }
        return result
    }

    private static func overlap(_ count: Int) -> Int { count / 10 }

    /// With a full read the host retains adjacent slices in source order.
    /// Inspect both sides of the overlap, not just the apparent line break
    /// at the end of one slice. A page or OCR layer has its own boundaries.
    static func splitRows(between left: ContextItem, and right: ContextItem) -> (end: Bool, start: Bool) {
        let a = left.source.position, b = right.source.position
        guard a.prefix(while: { $0 != "L" }) == b.prefix(while: { $0 != "L" }),
              a.contains(" · OCR-") == b.contains(" · OCR-") else { return (false, false) }
        let width = overlap(left.text.count)
        guard width > 0, left.text.suffix(width).utf8.elementsEqual(right.text.prefix(width).utf8)
        else { return (true, true) }
        let end = right.text.dropFirst(width).first?.isNewline != true
        let start = left.text.dropLast(width).last?.isNewline != true
        return (end, start)
    }

    private static func slice(_ doc: LibraryDocument, pages: [(native: String, recognized: String)], pdf: Bool) throws -> [Passage] {
        var result = [Passage]()
        let gaps = pages.indices.filter { pages[$0].native.isEmpty && pages[$0].recognized.isEmpty }
        let missing = gaps.isEmpty ? nil : gaps.map { String($0 + 1) }.joined(separator:",")
        for (i, page) in pages.enumerated() {
            for (text, recognized) in [(page.native,false),(page.recognized,true)] {
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                let mode = recognized ? " · OCR-" + LocalImport.digest(Data(text.utf8)).prefix(16) : ""
                var start = text.startIndex
                var line = 1
                while start < text.endIndex {
                    try Task.checkCancellation()
                    guard result.count < 2000 else { throw StorageError("Split the document before importing.") }
                    let slice = text[start...].prefix(1500)
                    let count = slice.utf8.count > 2400 ? 600 : 1500
                    let part = slice.prefix(count)
                    let end = part.endIndex
                    let last = line + part.filter(\.isNewline).count
                    let position = (pdf ? "p. \(i + 1) " : "") + "L\(line)–\(last)\(mode) · \(result.count + 1)"
                    result.append(Passage(location: .init(doc.id, version: doc.version, position: position),
                        name: doc.name, text: String(part), missingPages:missing))
                    if end == text.endIndex { break }
                    let next = part.dropLast(overlap(count)).endIndex
                    line += text[start..<next].filter(\.isNewline).count
                    start = next
                }
            }
        }
        guard !result.isEmpty else { throw StorageError("No readable text. Scanned pages need text recognition.") }
        return result
    }
}
