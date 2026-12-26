import AidesCore
import Foundation

/// Search's top-level ISBN, date and language arrays mix every translation.
/// Use only the matching edition document or an individually identified entry.
struct OpenLibraryPage {
    let query: OpenLibraryQuery
    private var partial = false

    init(_ query: OpenLibraryQuery) { self.query = query }

    func result(_ status: String, rows: [CJ] = [], total: Int? = nil, more: Bool = false, retry: Int? = nil) -> CJ {
        var summary: [String: CJ] = [
            "status": .string(status), "checked": .string(Date.now.ISO8601Format()), "page": .int(query.page)
        ]
        summary["total"] = total.map(CJ.int)
        summary["retryAfter"] = retry.map(CJ.int)
        if more && query.page < 1000 { summary["next"] = .int(query.page + 1) }
        return .object(["summary": .array([.object(summary)]), "items": .array(rows)])
    }

    mutating func project(_ data: Data) throws -> CJ {
        let invalid = ComponentAdapterError.invalid
        guard let root = try? ComponentJSONDocument.decode(data, path: "Open Library", maxDepth: 24)
        else { throw invalid }
        let total: Int, records: [CJ]
        switch query.scope {
        case .works:
            guard root["start"]?.intValue == query.offset,
                  let count = (root["numFound"] ?? root["num_found"])?.intValue,
                  let docs = root["docs"]?.arrayValue else { throw invalid }
            if root["numFoundExact"] == .bool(false) { partial = true }
            total = count
            records = docs
        case .editions(let work):
            guard root["links"]?["work"] == .string("/works/" + work),
                  let count = root["size"]?.intValue, let entries = root["entries"]?.arrayValue else { throw invalid }
            total = count
            records = entries
        case .edition:
            total = 1
            records = [root]
        }
        guard (0...1_000_000_000).contains(total), records.count <= OpenLibraryQuery.pageSize else { throw invalid }
        let remaining = max(0, total - query.offset)
        if records.count != min(remaining, OpenLibraryQuery.pageSize) { partial = true }
        var rows = [CJ](), seen = Set<String>()
        for record in records {
            let row: CJ?
            switch query.scope {
            case .works(let isbn):
                row = try search(record, matching: isbn)
            case .editions(let work):
                row = try edition(record, work: work, expected: nil)
            case .edition(let id):
                row = try edition(record, work: nil, expected: id)
            }
            guard let row, let id = row["id"]?.stringValue, seen.insert(id).inserted else {
                partial = true
                continue
            }
            rows.append(row)
        }
        return result(partial ? "partial" : rows.isEmpty ? "empty" : "ok", rows: rows,
                      total: total, more: remaining > OpenLibraryQuery.pageSize)
    }

    private func id(_ key: CJ?, work: Bool) throws -> String {
        guard let value = key?.stringValue else { throw ComponentAdapterError.invalid }
        let prefix = work ? "/works/" : "/books/"
        let raw = value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
        guard OpenLibraryQuery.valid(raw, work: work) else { throw ComponentAdapterError.invalid }
        return raw
    }

    private mutating func text(_ value: String?, bytes: Int = 280) -> CJ? {
        guard let value else { return nil }
        let string = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !string.isEmpty, string.rangeOfCharacter(from: .controlCharacters) == nil else {
            partial = true
            return nil
        }
        if string.utf8.count <= bytes { return .string(string) }
        partial = true
        var short = ""
        for c in string {
            guard short.utf8.count + c.utf8.count <= bytes else { break }
            short.append(c)
        }
        return .string(short + "…")
    }

    private mutating func list(_ strings: [String], bytes: Int = 180) -> CJ? {
        guard !strings.isEmpty else { return nil }
        if strings.count > 8 { partial = true }
        return text(strings.prefix(8).joined(separator: ", "), bytes: bytes)
    }

    private mutating func base(_ record: CJ, id: String, work: Bool) throws -> [String: CJ] {
        guard let title = text(record["title"]?.stringValue) else { throw ComponentAdapterError.invalid }
        return [
            "id": .string(id), "title": title, "provider": .string("Open Library"),
            "link": .string("https://openlibrary.org/" + (work ? "works/" : "books/") + id)
        ]
    }

    private mutating func search(_ record: CJ, matching isbn: String?) throws -> CJ? {
        let work = try id(record["key"], work: true)
        var row = try base(record, id: work, work: true)
        row["work"] = .string(work)
        row["authors"] = list(record["author_name"]?.list.compactMap(\.stringValue) ?? [], bytes: 320)
        if let count = record["edition_count"]?.intValue, (0...1_000_000).contains(count) { row["count"] = .int(count) }
        if let year = record["first_publish_year"]?.intValue, (-9999...9999).contains(year) { row["firstYear"] = .int(year) }
        if let doc = record["editions"]?["docs"]?.list.first {
            row["edition"] = .string(try id(doc["key"], work: false))
            row["editionTitle"] = text(doc["title"]?.stringValue)
            let numbers = metadata(doc, indexed: true, row: &row)
            if let isbn, !numbers.contains(isbn) { return nil }
        } else if isbn != nil { return nil }
        else { partial = true }
        if row["authors"] == nil { partial = true }
        return .object(row)
    }

    private mutating func edition(_ record: CJ, work: String?, expected: String?) throws -> CJ {
        let item = try id(record["key"], work: false)
        guard (expected == nil || expected == item), record["type"]?["key"] == .string("/type/edition")
        else { throw ComponentAdapterError.invalid }
        let works = try (record["works"]?.list ?? []).map { try id($0["key"], work: true) }
        guard work == nil || works.contains(where: { $0 == work }) else { throw ComponentAdapterError.invalid }
        var row = try base(record, id: item, work: false)
        row["edition"] = .string(item)
        row["work"] = work.map(CJ.string) ?? list(works)
        row["editionName"] = text(record["edition_name"]?.stringValue, bytes: 120)
        row["authors"] = text(record["by_statement"]?.stringValue, bytes: 320)
        if row["authors"] == nil {
            let ids = record["authors"]?.list.compactMap { author -> String? in
                guard let key = author["key"]?.stringValue,
                      key.wholeMatch(of: /\/authors\/OL[1-9][0-9]{0,14}A/) != nil else { return nil }
                return String(key.dropFirst("/authors/".count))
            } ?? []
            row["authors"] = list(ids)
        }
        row["updated"] = text(record["last_modified"]?["value"]?.stringValue, bytes: 48)
        _ = metadata(record, indexed: false, row: &row)
        if row["work"] == nil || row["authors"] == nil { partial = true }
        return .object(row)
    }

    private mutating func metadata(_ book: CJ, indexed: Bool, row: inout [String: CJ]) -> [String] {
        let languages = book[indexed ? "language" : "languages"]?.list.compactMap { field -> String? in
            if indexed { return field.stringValue }
            guard let key = field["key"]?.stringValue, key.hasPrefix("/languages/") else { return nil }
            return String(key.dropFirst("/languages/".count))
        } ?? []
        row["language"] = list(languages.filter { $0.wholeMatch(of: /[a-z]{3}/) != nil })
        row["publisher"] = list(book[indexed ? "publisher" : "publishers"]?.list.compactMap(\.stringValue) ?? [])
        let date = book["publish_date"]
        row["published"] = indexed ? list(date?.list.compactMap(\.stringValue) ?? []) : text(date?.stringValue, bytes: 120)
        var numbers = [String]()
        for field in (indexed ? ["isbn"] : ["isbn_13", "isbn_10"]) {
            for raw in book[field]?.list ?? [] {
                guard let number = raw.stringValue.flatMap(OpenLibraryQuery.isbn) else { partial = true; continue }
                if !numbers.contains(number) { numbers.append(number) }
                if numbers.count == 8 { partial = true; break }
            }
        }
        row["isbn"] = list(numbers)
        if row["language"] == nil || row["publisher"] == nil || row["published"] == nil { partial = true }
        return numbers
    }
}
