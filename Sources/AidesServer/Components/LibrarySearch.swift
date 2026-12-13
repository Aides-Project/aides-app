import AidesCore
import Foundation
import PDFKit
import SQLite3

struct Passage: Sendable, Codable, Hashable {
    let location: SourceLocation
    let name: String
    let text: String
    var searchable: String { name + " " + text }
}

struct LibrarySearch {
    let hits: [Passage]
    let degraded: Bool

    // Build the ranking corpus only from authorized partitions. Global BM25 statistics
    // would allow another Area's documents to influence even the order of results.
    init(_ query: String, in passages: [Passage], limit: Int = 8) {
        let corpus = Array(passages.prefix(2000))
        let phrase = query.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"“”")))
        guard !phrase.isEmpty, !corpus.isEmpty else { hits = []; degraded = false; return }
        let exact = corpus.indices.filter { corpus[$0].searchable.localizedCaseInsensitiveContains(phrase) }
        let ranked = Self.bm25(phrase, corpus)
        degraded = ranked == nil
        let lexical = ranked ?? corpus.indices.prefix(300).filter { ContextBuilder.score(phrase, in: corpus[$0].searchable) > 0 }
        var scores: [Int: Double] = [:]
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
        for i in order {
            let item = corpus[i]
            if counts[item.location.id, default: 0] >= 3 { continue }
            counts[item.location.id, default: 0] += 1
            selected.append(item)
            if selected.count >= limit { break }
        }
        hits = selected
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

    private static func bm25(_ query: String, _ corpus: [Passage]) -> [Int]? {
        let terms = tokens(query, query: true).prefix(48)
        guard !terms.isEmpty else { return [] }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(":memory:", &db) == SQLITE_OK,
              sqlite3_exec(db, "CREATE VIRTUAL TABLE docs USING fts5(tokens); BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
        var insert: OpaquePointer?
        defer { sqlite3_finalize(insert) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_prepare_v2(db, "INSERT INTO docs(rowid,tokens) VALUES (?,?)", -1, &insert, nil) == SQLITE_OK else { return nil }
        for (i, item) in corpus.enumerated() {
            if Task.isCancelled { return [] }
            let words = tokens(item.searchable, query: false).joined(separator: " ")
            sqlite3_bind_int64(insert, 1, Int64(i))
            sqlite3_bind_text(insert, 2, words, -1, transient)
            guard sqlite3_step(insert) == SQLITE_DONE else { return nil }
            sqlite3_reset(insert)
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { return nil }
        var cursor: OpaquePointer?
        defer { sqlite3_finalize(cursor) }
        let sql = "SELECT rowid FROM docs WHERE docs MATCH ? ORDER BY bm25(docs),rowid LIMIT 100"
        guard sqlite3_prepare_v2(db, sql, -1, &cursor, nil) == SQLITE_OK else { return nil }
        let expression = terms.map { "\"" + $0 + "\"" }.joined(separator: " OR ")
        sqlite3_bind_text(cursor, 1, expression, -1, transient)
        var result: [Int] = []
        while sqlite3_step(cursor) == SQLITE_ROW { result.append(Int(sqlite3_column_int64(cursor, 0))) }
        return result
    }
}

struct RecordFilter: Codable, Sendable {
    enum Operation: String, Codable, Sendable { case rows, count, sum, group }
    let operation: Operation
    let field: String
    let equals: String?
    func apply(to text: String) throws -> String {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
        guard let head = lines.first, Set(head).count == head.count, let index = head.firstIndex(of: field),
              !text.contains("\""), lines.count <= 5001, lines.allSatisfy({ $0.count == head.count }) else {
            throw StorageError("Use a simple CSV table with a valid field.")
        }
        let rows = lines.dropFirst().filter { equals == nil || $0[index] == equals }
        switch operation {
        case .rows: return rows.prefix(20).map { $0.joined(separator: ",") }.joined(separator: "\n")
        case .count: return String(rows.count)
        case .sum:
            let values = rows.compactMap { Double($0[index]) }
            guard values.count == rows.count, values.allSatisfy(\.isFinite) else { throw StorageError("Expected a numeric field.") }
            return String(values.reduce(0,+))
        case .group:
            let groups = Dictionary(grouping: rows, by: { $0[index] })
            return groups.keys.sorted().prefix(20).map { $0 + ": " + String(groups[$0]?.count ?? 0) }.joined(separator: "\n")
        }
    }
}

extension ComponentRegistry {
    func file(_ id: UUID) -> URL { data.appending(path: "Libraries/" + id.uuidString) }

    func verified(_ document: LibraryDocument) throws -> Data {
        let raw = try LocalImport.read(file(document.id), limit: 2_097_152)
        guard LocalImport.digest(raw) == document.digest else { throw StorageError("The library copy changed. Import it again.") }
        return raw
    }

    func passages(_ doc: LibraryDocument) throws -> [Passage] {
        let bytes = try verified(doc)
        let pages: [String]
        let pdf = doc.name.lowercased().hasSuffix(".pdf")
        if pdf {
            guard let document = PDFDocument(data: bytes), document.pageCount <= 300 else {
                throw StorageError("Unreadable or oversized PDF.")
            }
            pages = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
        } else if let text = String(data: bytes, encoding: .utf8), !text.contains("\0") {
            pages = [text]
        } else { throw StorageError("Expected UTF-8 text.") }
        guard pages.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw StorageError("No readable text. Scanned pages need text recognition.")
        }
        var result = [Passage]()
        for (i, page) in pages.enumerated() {
            var start = page.startIndex
            var line = 1
            while start < page.endIndex {
                try Task.checkCancellation()
                guard result.count < 2000 else { throw StorageError("Split the document before importing.") }
                let slice = page[start...].prefix(1500)
                let count = slice.utf8.count > 2400 ? 600 : 1500
                let part = slice.prefix(count)
                let end = part.endIndex
                let last = line + part.filter(\.isNewline).count
                let position = (pdf ? "p. \(i + 1) " : "") + "L\(line)–\(last) · \(result.count + 1)"
                result.append(Passage(location: .init(doc.id, version: doc.version, position: position),
                    name: doc.name, text: String(part)))
                if end == page.endIndex { break }
                let next = part.dropLast(count / 10).endIndex
                line += page[start..<next].filter(\.isNewline).count
                start = next
            }
        }
        return result
    }
}
